// Standalone NTFS-3G exercise. This translation unit is never linked to the
// extension. Its only backing store is a private copy of the pinned partition.
#include "MemoryTrial.h"
#include "Snapshot.c"
#include <ntfs-3g/dir.h>
#include <ntfs-3g/attrib.h>

struct trial {
    struct snapshot source;
    unsigned char *copy;
    unsigned writes, barriers;
    int fail_barrier, poisoned;
};

static int open_copy(struct ntfs_device *dev, int flags) {
    if (NDevOpen(dev) || flags != O_RDWR) { errno = EINVAL; return -1; }
    NDevSetOpen(dev);
    return 0;
}

static s64 write_at(struct ntfs_device *dev, const void *bytes, s64 count, s64 offset) {
    struct trial *t = dev->d_private;
    if (t->poisoned || !NDevOpen(dev) || NDevReadOnly(dev) || !bytes ||
        offset < 0 || offset > capacity || count < 0 || count > capacity - offset) {
        t->poisoned = 1;
        errno = EIO;
        return -1;
    }
    memcpy(t->copy + offset, bytes, (size_t)count);
    NDevSetDirty(dev);
    ++t->writes;
    return count;
}

static s64 write_next(struct ntfs_device *dev, const void *bytes, s64 count) {
    struct trial *t = dev->d_private;
    s64 n = write_at(dev, bytes, count, t->source.position);
    if (n > 0) t->source.position += n;
    return n;
}

static int barrier(struct ntfs_device *dev) {
    struct trial *t = dev->d_private;
    ++t->barriers;
    if (t->poisoned || t->fail_barrier) {
        t->poisoned = 1;
        errno = EIO;
        return -1;
    }
    NDevClearDirty(dev);
    return 0;
}

static int close_copy(struct ntfs_device *dev) {
    int status = ntfs_device_sync(dev);
    NDevClearOpen(dev);
    return status;
}

static int document(ntfs_volume *vol, int create) {
    ntfschar folder[] = {'f', 'o', 'l', 'd', 'e', 'r'};
    ntfschar name[] = {'r', 'e', 'n', 'a', 'm', 'e', 'd', '-', 0xe4, '.', 't', 'x', 't'};
    unsigned char payload[8193], readback[sizeof payload];
    for (size_t i = 0; i < sizeof payload; ++i) payload[i] = (unsigned char)i;
    ntfs_inode *root = ntfs_inode_open(vol, FILE_root);
    if (!root) return 0;
    ntfs_inode *dir = create ? ntfs_create(root, 0, folder, 6, S_IFDIR)
                             : ntfs_pathname_to_inode(vol, root, "folder");
    if (!dir) { ntfs_inode_close(root); return 0; }
    ntfs_inode *file = NULL;
    if (create) {
        file = ntfs_create(dir, 0, name, 13, S_IFREG);
    } else {
        u64 ref = ntfs_inode_lookup_by_name(dir, name, 13);
        if (ref != (u64)-1) file = ntfs_inode_open(vol, ref);
    }
    int ok = 0;
    if (file) {
        ntfs_attr *data = ntfs_attr_open(file, AT_DATA, AT_UNNAMED, 0);
        if (data) {
            ok = (!create || ntfs_attr_pwrite(data, 0, sizeof payload, payload) == sizeof payload) &&
                data->data_size == sizeof payload &&
                ntfs_attr_pread(data, 0, sizeof readback, readback) == sizeof readback &&
                !memcmp(payload, readback, sizeof payload);
            ntfs_attr_close(data);
        }
        if (ntfs_inode_close_in_dir(file, dir)) ok = 0;
    }
    if (ntfs_inode_close_in_dir(dir, root)) ok = 0;
    if (ntfs_inode_close(root)) ok = 0;
    return ok;
}

int memory_trial(void *bytes, size_t length, int inject) {
    if (!inspect_snapshot(bytes, length)) return 0;
    struct trial t = { .source.bytes = bytes, .copy = bytes };
    struct ntfs_device_operations ops = {
        .open = open_copy, .close = close_copy, .seek = seek_to, .pread = copy_at,
        .read = copy_next, .write = write_next, .pwrite = write_at,
        .sync = barrier, .stat = attributes, .ioctl = unsupported
    };
    struct ntfs_device *dev = ntfs_device_alloc("memory", 0, &ops, &t);
    if (!dev) return 0;
    ntfs_volume *vol = ntfs_device_mount(dev, NTFS_MNT_NONE);
    if (!vol) { ntfs_device_free(dev); return 0; }
    int ok = !NVolReadOnly(vol) && document(vol, 1) && t.writes && NDevDirty(dev);
    t.fail_barrier = inject;
    int flushed = ntfs_device_sync(dev);
    unsigned writes = t.writes;
    if (inject) {
        t.fail_barrier = 0;
        ok = ok && flushed < 0 && t.poisoned && ntfs_device_sync(dev) < 0 &&
            write_at(dev, "x", 1, 0) < 0;
    } else {
        ok = ok && !flushed && !NDevDirty(dev);
    }
    int closed = ntfs_umount(vol, FALSE);
    if (!ok || !t.barriers || t.source.refused) return 0;
    if (inject) return closed < 0 && t.poisoned && t.writes == writes;
    if (closed || t.poisoned || !inspect_snapshot(bytes, length)) return 0;
    struct snapshot reopened = { .bytes = bytes };
    ops.open = start; ops.close = finish; ops.write = refuse;
    ops.pwrite = refuse_at; ops.sync = clean;
    dev = ntfs_device_alloc("reopen", 0, &ops, &reopened);
    if (!dev) return 0;
    vol = ntfs_device_mount(dev, NTFS_MNT_RDONLY);
    if (!vol) { ntfs_device_free(dev); return 0; }
    ok = NVolReadOnly(vol) && document(vol, 0);
    return !ntfs_umount(vol, FALSE) && !reopened.refused && ok;
}
