/* Interrupt the second directory sync after the new policy is renamed. */
#include <assert.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>
static int remaining;
static int test_sync(int fd) {
    struct stat s;
    if (remaining && !fstat(fd, &s) && S_ISDIR(s.st_mode) && --remaining == 0) {
        errno = EIO;
        return -1;
    }
    return fsync(fd);
}
#define fsync test_sync
#include "../../scripts/filesystems/ntfs-mount.c"
#undef fsync

int main(int argc, char **argv) {
    assert(argc == 2);
    const char *root = argv[1];
    assert(ntfs_initialize_policy(root));
    assert(ntfs_save_policy(root, 77, true));
    bool restricted = false;
    assert(ntfs_load_policy(root, 77, &restricted) && restricted);
    remaining = 2;
    assert(!ntfs_save_policy(root, 77, false) && !remaining);
    assert(!ntfs_load_policy(root, 77, &restricted));
    assert(!ntfs_save_policy(root, 77, false));
    assert(!ntfs_initialize_policy(root));
}
