// Regular-file tests of the exact pre-exec handoff. No device or DA session.
#define main unused_observer_entry
#include "guest_arrival.c"
#undef main
#include <assert.h>

static void check(int ntfs) {
    char path[] = "/private/tmp/porpoise-lock.XXXXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    unsigned char header[4096] = {0};
    if (ntfs) {
        memcpy(header + 3, "NTFS    ", 8);
        header[510] = 0x55;
        header[511] = 0xaa;
    } else {
        header[1080] = 0x53;
        header[1081] = 0xef;
        header[1082] = 1;
        header[1120] = 0x40;
    }
    assert(ftruncate(fd, 67108864) == 0 && pwrite(fd, header, sizeof header, 0) == sizeof header);
    assert(fingerprint(fd, expected));
    assert(dup2(fd, STDIN_FILENO) == STDIN_FILENO);
    close(fd);
    assert(lockGuestImage(ntfs));
    assert(lockGuestImage(ntfs));
    assert(!lockGuestImage(!ntfs));
    pid_t pid = fork();
    assert(pid >= 0);
    if (!pid) {
        struct flock whole = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
        int rc = fcntl(STDIN_FILENO, F_SETLK, &whole);
        _exit(rc == -1 && (errno == EAGAIN || errno == EACCES) ? 0 : 1);
    }
    int status;
    assert(waitpid(pid, &status, 0) == pid && status == 0);
    assert(pwrite(STDIN_FILENO, "x", 1, 67108864) == 1);
    assert(!lockGuestImage(ntfs));
    assert(ftruncate(STDIN_FILENO, 67108864) == 0);
    assert(lockGuestImage(ntfs));
    assert(pwrite(STDIN_FILENO, "x", 1, 67108863) == 1);
    assert(!lockGuestImage(ntfs));
    assert(unlink(path) == 0);
    assert(dup2(STDERR_FILENO, STDIN_FILENO) == STDIN_FILENO);
}

int main(void) {
    check(1);
    check(0);
    puts("Worker lock, contention and last-byte substitution checks passed");
    return 0;
}
