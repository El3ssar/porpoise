// Laboratory-only process. ext4_mount here registers a userspace library
// instance, never a kernel volume. Only generated regular files are accepted.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include "ext4.h"
#include "ext4_fs.h"
#include "ext4_super.h"
#include <errno.h>
#include <fcntl.h>
#include "ext4_blockdev.h"

// The parent supplies the generated regular file as stdin. No path is reopened.
enum { sector = 512, sectors = 131072 };
static int checking;
static int boundaries[3];
static int writes, descriptors, commits, interrupt_after;
static int opened(struct ext4_blockdev *dev) { return 0; }

static int in_range(uint64_t lba, uint32_t count) {
    return lba < sectors && count && count <= sectors - lba;
}

static int read_blocks(struct ext4_blockdev *dev, void *buf, uint64_t lba, uint32_t count) {
    if (!in_range(lba, count)) return EINVAL;
    size_t bytes = count * sector;
    return pread(STDIN_FILENO, buf, bytes, lba * sector) == (ssize_t)bytes ? 0 : EIO;
}

static int observe(struct ext4_blockdev *dev, const void *buf, uint64_t lba, uint32_t count) {
    if (!in_range(lba, count)) return EINVAL;
    size_t bytes = count * sector;
    if (checking) _exit(78);
    // Process-exit cuts only. A successful fsync does not model a controller losing power.
    if (pwrite(STDIN_FILENO, buf, bytes, lba * sector) != (ssize_t)bytes ||
        fsync(STDIN_FILENO) != 0) _exit(74);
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

EXT4_BLOCKDEV_STATIC_INSTANCE(fixture, sector, sectors, opened, read_blocks, observe, opened, NULL, NULL);

// Only the generated 64 MiB layouts are in scope. Never initialize lazy groups here.
static int valid_groups(void) {
    checking = 1;
    if (ext4_mount("trial", "/", true)) return 0;
    struct ext4_fs *fs = fixture.fs;
    uint32_t groups = ext4_block_group_cnt(&fs->sb);
    int ok = groups && groups <= 8 && ext4_sb_feature_ro_com(&fs->sb, EXT4_FRO_COM_METADATA_CSUM);
    for (uint32_t i = 0; ok && i < groups; ++i) {
        struct ext4_block_group_ref ref;
        ok = !ext4_fs_read_group_descriptor(fs, i, &ref) && !ext4_fs_put_block_group_ref(&ref);
    }
    if (ext4_umount("/")) return 0;
    checking = 0;
    return ok;
}

#define CHECK(call) do { int rc = (call); if (rc) { \
    fprintf(stderr, "%s returned %d\n", #call, rc); return 1; \
} } while (0)

int main(int argc, char **argv) {
    struct stat status, named, parent;
    if (argc != 2 || !getuid() || getuid() != geteuid() || fstat(STDIN_FILENO, &status) ||
        lstat(".", &parent) || parent.st_uid != getuid() || (parent.st_mode & 077) ||
        lstat("fixture", &named) || named.st_dev != status.st_dev || named.st_ino != status.st_ino ||
        (fcntl(STDIN_FILENO, F_GETFL) & (O_ACCMODE | O_APPEND)) != O_RDWR ||
        !S_ISREG(status.st_mode) || status.st_nlink != 1 || status.st_uid != getuid() ||
        status.st_size != 67108864) return 77;
    char *end;
    long requested = strtol(argv[1], &end, 10);
    if (end == argv[1] || *end || requested < -1025 || requested > 1024) return 77;
    interrupt_after = (int)requested;
    int recovery = interrupt_after < 0;
    if (recovery) interrupt_after = -interrupt_after - 1;
    CHECK(ext4_device_register(&fixture, "trial"));
    if (!valid_groups()) return 41;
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
