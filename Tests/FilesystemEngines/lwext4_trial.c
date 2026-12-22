// Laboratory-only process. ext4_mount here registers a userspace library
// instance, never a kernel volume. Only generated regular files are accepted.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include "ext4.h"
#include "file_dev.h"

static int (*write_blocks)(struct ext4_blockdev *, const void *, uint64_t, uint32_t);
static int boundaries[3];
static int writes, descriptors, commits, interrupt_after;

static int observe(struct ext4_blockdev *dev, const void *buf, uint64_t lba, uint32_t count) {
    int result = write_blocks(dev, buf, lba, count);
    if (result) return result;
    /* Include this complete callback in the process-exit cut. This flushes
       stdio only, and does not model loss of power to the storage device. */
    if (fflush(NULL)) _exit(74);
    const unsigned char *block = buf;
    for (uint32_t i = 0; i < count; ++i, block += dev->bdif->ph_bsize) {
        if (memcmp(block, "\xc0\x3b\x39\x98\0\0\0", 7)) continue;
        if (block[7] == 1) descriptors++;
        if (block[7] == 2) {
            if (commits == 3) _exit(75);
            boundaries[commits++] = writes + 1;
        }
    }
    if (++writes == interrupt_after) {
        if (dprintf(STDOUT_FILENO, "%d %d %d %d %d\n", writes, commits,
                    boundaries[0], boundaries[1], boundaries[2]) < 0) _exit(76);
        _exit(73);
    }
    return 0;
}

#define CHECK(call) do { int rc = (call); if (rc) { \
    fprintf(stderr, "%s returned %d\n", #call, rc); return 1; \
} } while (0)

int main(int argc, char **argv) {
    struct stat status;
    if (argc != 2 || !getuid() || getuid() != geteuid() || lstat("fixture", &status) ||
        !S_ISREG(status.st_mode) || status.st_nlink != 1 || status.st_uid != getuid() ||
        status.st_size != 67108864) return 77;
    interrupt_after = atoi(argv[1]);
    int recovery = interrupt_after < 0;
    if (recovery) interrupt_after = -interrupt_after - 1;
    file_dev_name_set("fixture");
    struct ext4_blockdev *dev = file_dev_get();
    write_blocks = dev->bdif->bwrite;
    dev->bdif->bwrite = observe;
    CHECK(ext4_device_register(dev, "trial"));
    int result = ext4_mount("trial", "/", false);
    if (result) return 41;
    if (recovery) {
        CHECK(ext4_recover("/"));
    } else {
        CHECK(ext4_journal_start("/"));
        ext4_file file;
        CHECK(ext4_fopen(&file, "/first", "wb"));
        unsigned char bytes[8193];
        for (size_t i = 0; i < sizeof bytes; ++i) bytes[i] = i % 256;
        size_t count = 0;
        CHECK(ext4_fwrite(&file, bytes, sizeof bytes, &count));
        if (count != sizeof bytes) return 2;
        CHECK(ext4_fclose(&file));
        CHECK(ext4_frename("/first", "/saved"));
        CHECK(ext4_journal_stop("/"));
    }
    CHECK(ext4_umount("/"));
    printf("%d %d %d %d %d %d\n", writes, descriptors, commits, boundaries[0], boundaries[1], boundaries[2]);
    return 0;
}
