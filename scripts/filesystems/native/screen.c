#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <ntfs-3g/volume.h>
#include <ntfs-3g/inode.h>

#include <ntfs-3g/logfile.h>
#include <stdlib.h>
#include <grp.h>
#include <sys/resource.h>
#include "../ext4-policy.h"

// Only the read-only descriptor on stdin is used for I/O. Run the filesystem
// parser without root privileges, bounded to the selected partition.
static s64 capacity, base_offset;
struct snapshot {
    s64 position;
    int refused;
};

static int start(struct ntfs_device *dev, int flags) {
    if (NDevOpen(dev) || flags != O_RDONLY) { errno = EROFS; return -1; }
    NDevSetReadOnly(dev);
    NDevSetOpen(dev);
    return 0;
}

static int finish(struct ntfs_device *dev) {
    NDevClearOpen(dev);
    return 0;
}

static s64 seek_to(struct ntfs_device *dev, s64 delta, int origin) {
    struct snapshot *image = dev->d_private;
    s64 base;
    switch (origin) {
        case SEEK_SET: base = 0; break;
        case SEEK_CUR: base = image->position; break;
        case SEEK_END: base = capacity; break;
        default: errno = EINVAL; return -1;
    }
    if (delta < -base || delta > capacity - base) { errno = EINVAL; return -1; }
    return image->position = base + delta;
}

static s64 copy_at(struct ntfs_device *dev, void *out, s64 count, s64 offset) {
    struct snapshot *image = dev->d_private;
    if (!NDevOpen(dev) || !out || offset < 0 || offset > capacity || count < 0) {
        errno = EINVAL;
        return -1;
    }
    if (count > capacity - offset) count = capacity - offset;
    if (count > (64 << 20) || pread(0, out, count, base_offset + offset) != count) {
        image->refused = 1;
        errno = EIO;
        return -1;
    }
    return count;
}

static s64 copy_next(struct ntfs_device *dev, void *out, s64 count) {
    struct snapshot *image = dev->d_private;
    s64 n = copy_at(dev, out, count, image->position);
    if (n > 0) image->position += n;
    return n;
}

static s64 refuse(struct ntfs_device *dev, const void *bytes, s64 count) {
    ((struct snapshot *)dev->d_private)->refused = 1;
    errno = EROFS;
    return -1;
}

static s64 refuse_at(struct ntfs_device *dev, const void *bytes, s64 count, s64 offset) {
    return refuse(dev, bytes, count);
}

static int clean(struct ntfs_device *dev) { return 0; }

static int attributes(struct ntfs_device *dev, struct stat *info) {
    memset(info, 0, sizeof(*info));
    info->st_mode = S_IFREG | 0400;
    info->st_size = capacity;
    info->st_blksize = 512;
    return 0;
}

static int unsupported(struct ntfs_device *dev, unsigned long request, void *arg) {
    errno = ENOTTY;
    return -1;
}

static int clean_log(ntfs_volume *vol) {
    ntfs_inode *file = ntfs_inode_open(vol, FILE_LogFile);
    if (!file) return 0;
    ntfs_attr *data = ntfs_attr_open(file, AT_DATA, AT_UNNAMED, 0);
    RESTART_PAGE_HEADER *page = NULL;
    int ok = data && ntfs_check_logfile(data, &page) && ntfs_is_logfile_clean(data, page) &&
        (!page || le16_to_cpu(page->major_ver) < 2);
    free(page);
    if (data) ntfs_attr_close(data);
    return !ntfs_inode_close(file) && ok;
}

static int healthy_ntfs(void) {
    struct snapshot image = {0};
    struct ntfs_device_operations ops = {
        .open = start, .close = finish, .seek = seek_to, .pread = copy_at,
        .read = copy_next, .write = refuse, .pwrite = refuse_at,
        .sync = clean, .stat = attributes, .ioctl = unsupported
    };
    struct ntfs_device *dev = ntfs_device_alloc("partition", 0, &ops, &image);
    if (!dev) return 0;
    ntfs_volume *vol = ntfs_device_mount(dev, NTFS_MNT_RDONLY);
    if (!vol) { ntfs_device_free(dev); return 0; }
    int ok = NVolReadOnly(vol) && !(le16_to_cpu(vol->flags) & ~0x0080u) && vol->major_ver == 3 &&
        vol->minor_ver == 1 && !ntfs_volume_check_hiberfile(vol, 0) && clean_log(vol);
    return !ntfs_umount(vol, FALSE) && !image.refused && ok;
}

int main(int argc, char **argv) {
    if (argc != 4 || (fcntl(0, F_GETFL) & O_ACCMODE) != O_RDONLY) return 2;
    if (!geteuid() && (setgroups(0, NULL) || setgid(65534) || setuid(65534))) return 2;
    if (!geteuid() || !getuid()) return 2;
    struct rlimit cpu = {10,10};
    if (setrlimit(RLIMIT_CPU, &cpu)) return 2;
    base_offset = strtoll(argv[2], NULL, 10);
    capacity = strtoll(argv[3], NULL, 10);
    if (base_offset < 0 || capacity < (1 << 20) || base_offset > INT64_MAX - capacity) return 2;
    unsigned char header[4096], backup[512];
    if (pread(0, header, sizeof header, base_offset) != sizeof header) return 2;
    if (!strcmp(argv[1], "ext4"))
        return ext4_screen_header(header, sizeof header, capacity) != EXT4_READ_ONLY_CANDIDATE;
    if (strcmp(argv[1], "ntfs") || memcmp(header + 3, "NTFS    ", 8) ||
        ext4_le16(header + 11) != 512 || ext4_le16(header + 510) != 0xaa55 ||
        pread(0, backup, 512, base_offset + capacity - 512) != 512 ||
        memcmp(header, backup, 512)) return 1;
    return healthy_ntfs() ? 0 : 1;
}
