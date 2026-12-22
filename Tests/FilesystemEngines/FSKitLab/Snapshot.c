#include "Snapshot.h"
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <ntfs-3g/volume.h>
#include <ntfs-3g/inode.h>

enum { capacity = 64 << 20 };
struct snapshot {
    const unsigned char *bytes;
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
    memcpy(out, image->bytes + offset, (size_t)count);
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

int inspect_snapshot(const void *bytes, size_t length) {
    if (!bytes || length != capacity) return 0;
    struct snapshot image = { .bytes = bytes };
    struct ntfs_device_operations ops = {
        .open = start, .close = finish, .seek = seek_to, .pread = copy_at,
        .read = copy_next, .write = refuse, .pwrite = refuse_at,
        .sync = clean, .stat = attributes, .ioctl = unsupported
    };
    struct ntfs_device *dev = ntfs_device_alloc("snapshot", 0, &ops, &image);
    if (!dev) return 0;
    ntfs_volume *vol = ntfs_device_mount(dev, NTFS_MNT_RDONLY);
    if (!vol) {
        ntfs_device_free(dev);
        return 0;
    }
    int ok = NVolReadOnly(vol) && !(vol->flags & VOLUME_IS_DIRTY);
    ntfs_inode *root = ntfs_inode_open(vol, FILE_root);
    if (!root) ok = 0;
    else {
        if (!(root->mrec->flags & MFT_RECORD_IS_DIRECTORY)) ok = 0;
        if (ntfs_inode_close(root)) ok = 0;
    }
    return ntfs_umount(vol, FALSE) == 0 && !image.refused && ok;
}
