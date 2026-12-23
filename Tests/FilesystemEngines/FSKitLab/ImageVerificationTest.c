// Exercise the actual service checks without opening any device or launching
// the guest entry point. All reads below are synthetic.
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
static int failure, expectedFlags, opens, closes;
static int fakeOpen(const char *path, int flags, ...) {
    assert(!strcmp(path, "fixture") && flags == expectedFlags);
    opens++;
    if (failure == 1) { errno = EPERM; return -1; }
    if (failure == 2) { errno = EBUSY; return -1; }
    return 17;
}
static int fakeStat(int fd, struct stat *st) {
    assert(fd == 17);
    st->st_mode = failure == 3 ? S_IFREG : S_IFBLK;
    return 0;
}
static ssize_t fakeRead(int fd, void *data, size_t count, off_t offset) {
    assert(fd == 17 && count == 65536 && offset == 0);
    if (failure == 4) { errno = EACCES; return -1; }
    if (failure == 5) { errno = EPERM; return 1; }
    memset(data, failure == 6, count);
    return count;
}
static int fakeClose(int fd) { assert(fd == 17); closes++; return 0; }
#define open fakeOpen
#define fstat fakeStat
#define pread fakeRead
#define close fakeClose
#define main unusedGuestEntry
#include "USBApproval.c"
#undef main

static int reads, unmounts, rejectAt;
static int inspect(const char *path, size_t size, const char *pin, bool exclusive) {
    assert(!exclusive && strlen(pin) == 64);
    assert(!strcmp(path, reads ? "part" : "whole"));
    assert(size == (size_t)((reads ? 64 : 68) << 20));
    return ++reads == rejectAt ? failure : 0;
}
static int release(DADiskRef disk, const struct stat *console) {
    assert(!disk && !console && reads == 2);
    unmounts++;
    return 19;
}

int main(void) {
    const char *pin = "de2f256064a0af797747c2b97505dc0b9f3df0de4f489eac731c23ae9ca9cc31";
    int cases[] = {0, ACCESS_DENIED, IMAGE_UNREADABLE, IMAGE_UNREADABLE,
                   ACCESS_DENIED, IMAGE_UNREADABLE, IMAGE_MISMATCH};
    for (int exclusive = 0; exclusive <= 1; exclusive++) {
        expectedFlags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | (exclusive ? O_EXCL : 0);
        for (failure = 0; failure < 7; failure++) {
            opens = closes = 0;
            assert(verifyImage("fixture", 65536, pin, exclusive) == cases[failure]);
            assert(opens == 1 && closes == (failure != 1 && failure != 2));
        }
    }
    ntfs = true;
    for (rejectAt = 1; rejectAt <= 3; rejectAt++) {
        for (int i = 1; i < 7; i++) {
            failure = cases[i];
            reads = unmounts = 0;
            int result = verifyBeforeRelease("whole", "part", NULL, NULL, inspect, release);
            assert(result == (rejectAt == 3 ? 19 : failure));
            assert(unmounts == (rejectAt == 3) && reads == (rejectAt == 1 ? 1 : 2));
        }
    }
    puts("Passed 14 image checks and 18 simulated unmount decisions");
}
