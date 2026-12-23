#include "ntfs-mount.h"
#include "ntfs-diagnose.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

/* Sorted, bounded list of restrictions. Store a second, complemented copy
 * of each field so a single damaged field cannot clear a restriction.
 * The trust boundary is the private directory of the service owner. */
enum { capacity = 1024 };
struct field { uint64_t number, inverse; };
struct restrictions {
    struct field version, count;
    struct field serials[capacity];
};

static struct field encode(uint64_t n) { return (struct field){n, ~n}; }
static bool intact(struct field f) { return f.inverse == ~f.number; }

static bool valid(const struct restrictions *r) {
    if (!intact(r->version) || r->version.number != 1 || !intact(r->count) ||
        r->count.number > capacity) return false;
    uint64_t last = 0;
    for (unsigned i = 0; i < capacity; ++i) {
        struct field f = r->serials[i];
        if (i < r->count.number) {
            if (!intact(f) || f.number <= last) return false;
            last = f.number;
        } else if (f.number || f.inverse) return false;
    }
    return true;
}

static int directory(const char *root, int lock) {
    if (!root || !*root) return -1;
    int fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat s;
    if (fstat(fd, &s) || s.st_uid != geteuid() || (s.st_mode & 07777) != 0700 ||
        flock(fd, lock | LOCK_NB)) {
        close(fd);
        return -1;
    }
    return fd;
}

static bool read_store(int dir, struct restrictions *r) {
    int fd = openat(dir, "policy.bin", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat s;
    bool ok = !fstat(fd, &s) && S_ISREG(s.st_mode) && s.st_uid == geteuid() &&
        (s.st_mode & 07777) == 0600 && s.st_nlink == 1 && s.st_size == sizeof *r &&
        read(fd, r, sizeof *r) == sizeof *r && valid(r);
    return close(fd) == 0 && ok;
}

static bool settled(int dir) {
    struct stat s;
    return fstatat(dir, "pending", &s, AT_SYMLINK_NOFOLLOW) < 0 && errno == ENOENT;
}

static bool load(int dir, struct restrictions *r) {
    return settled(dir) && read_store(dir, r);
}

static bool store(int dir, const struct restrictions *r) {
    if (!valid(r)) return false;
    char name[64];
    snprintf(name, sizeof name, ".policy-%08x%08x", arc4random(), arc4random());
    int fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return false;
    bool ok = write(fd, r, sizeof *r) == sizeof *r && !fsync(fd);
    // Mark the transaction before replacing anything. A crash or uncertain
    // commit blocks every subsequent load, even if the new bytes are valid.
    if (close(fd) || !ok || mkdirat(dir, "pending", 0700) || fsync(dir) ||
        renameat(dir, name, dir, "policy.bin")) {
        unlinkat(dir, name, 0);
        return false;
    }
    struct restrictions check;
    if (fsync(dir) || !read_store(dir, &check) || memcmp(r, &check, sizeof check)) return false;
    // The policy is already durable. A lost marker removal can only deny access.
    return unlinkat(dir, "pending", AT_REMOVEDIR) == 0;
}

bool ntfs_initialize_policy(const char *root) {
    // Refuse to silently reset a prior installation, including a missing store.
    if (!root || mkdir(root, 0700)) return false;
    int dir = directory(root, LOCK_EX);
    if (dir < 0) return false;
    struct restrictions empty = {.version = encode(1), .count = encode(0)};
    bool ok = store(dir, &empty);
    close(dir);
    return ok;
}

static unsigned position(const struct restrictions *r, uint64_t serial) {
    unsigned i = 0;
    while (i < r->count.number && r->serials[i].number < serial) ++i;
    return i;
}

bool ntfs_load_policy(const char *root, uint64_t serial, bool *read_only) {
    if (!read_only || !serial) return false;
    int dir = directory(root, LOCK_SH);
    if (dir < 0) return false;
    struct restrictions r;
    bool ok = load(dir, &r);
    if (close(dir) || !ok) return false;
    unsigned i = position(&r, serial);
    *read_only = i < r.count.number && r.serials[i].number == serial;
    return true;
}

bool ntfs_save_policy(const char *root, uint64_t serial, bool read_only) {
    if (!serial) return false;
    int dir = directory(root, LOCK_EX);
    if (dir < 0) return false;
    struct restrictions r;
    bool ok = load(dir, &r);
    if (ok) {
        unsigned i = position(&r, serial), count = (unsigned)r.count.number;
        bool found = i < count && r.serials[i].number == serial;
        if (!found && read_only && count == capacity) ok = false;
        else if (read_only != found) {
            if (read_only) {
                for (unsigned j = count; j > i; --j) r.serials[j] = r.serials[j-1];
                r.serials[i] = encode(serial);
                r.count = encode(count+1);
            } else {
                for (unsigned j = i; j+1 < count; ++j) r.serials[j] = r.serials[j+1];
                r.serials[count-1] = (struct field){0};
                r.count = encode(count-1);
            }
            ok = store(dir, &r);
        }
    }
    close(dir);
    return ok;
}

struct ntfs_discovery {
    struct stat generation;
    struct ntfs_attachment attachment;
    int original;
    bool read_only;
};

static bool same_generation(const struct stat *a, const struct stat *b) {
    if (a->st_dev != b->st_dev || a->st_ino != b->st_ino || a->st_size != b->st_size ||
        a->st_mode != b->st_mode || a->st_nlink != 1 || b->st_nlink != 1) return false;
#ifdef __APPLE__
    struct timespec ac = a->st_ctimespec, bc = b->st_ctimespec, am = a->st_mtimespec, bm = b->st_mtimespec;
#else
    struct timespec ac = a->st_ctim, bc = b->st_ctim, am = a->st_mtim, bm = b->st_mtim;
#endif
    return ac.tv_sec == bc.tv_sec && ac.tv_nsec == bc.tv_nsec &&
           am.tv_sec == bm.tv_sec && am.tv_nsec == bm.tv_nsec;
}

static bool sample(int fd, uint64_t serial, struct stat *s) {
    int flags = fcntl(fd, F_GETFL);
    unsigned char bytes[8];
    if (flags < 0 || (flags & O_ACCMODE) != O_RDONLY || fstat(fd, s) ||
        !S_ISREG(s->st_mode) || s->st_nlink != 1 || s->st_uid != geteuid() ||
        pread(fd, bytes, 8, 72) != 8) return false;
    uint64_t id = 0;
    for (unsigned i = 0; i < 8; ++i) id |= (uint64_t)bytes[i] << (8*i);
    struct stat end;
    return serial == id && ntfs_diagnose_fd(fd, s->st_size) == HEALTHY &&
           !fstat(fd, &end) && same_generation(s, &end);
}

struct ntfs_discovery *ntfs_discover_fixture(const char *root, int discovery, struct ntfs_attachment before) {
    if (!before.registry || !before.serial || !before.eligible || !before.exclusive || before.paused) return NULL;
    struct ntfs_discovery *d = calloc(1, sizeof *d);
    if (!d) return NULL;
    d->attachment = before;
    d->original = discovery;
    if (!ntfs_load_policy(root, before.serial, &d->read_only) ||
        !sample(discovery, before.serial, &d->generation)) {
        free(d);
        return NULL;
    }
    return d;
}

void ntfs_forget_fixture(struct ntfs_discovery *d) { free(d); }

enum ntfs_access ntfs_rehearse_mount(const char *root, struct ntfs_discovery *d,
                                     int handoff, struct ntfs_attachment after) {
    if (!d) return REFUSE;
    struct ntfs_attachment before = d->attachment;
    d->attachment.registry = 0; // A new event always requires fresh discovery.
    if (d->original == handoff || !before.registry || before.registry != after.registry || before.serial != after.serial ||
        !after.eligible || !after.exclusive || after.paused || before.writable != after.writable) return REFUSE;
    struct stat last, current;
    bool ro;
    if (!sample(handoff, after.serial, &last) || !same_generation(&d->generation, &last) ||
        !ntfs_load_policy(root, after.serial, &ro) || ro != d->read_only ||
        fstat(d->original, &current) || !same_generation(&last, &current)) return REFUSE;
    return ntfs_decide((struct ntfs_facts){.health = HEALTHY, .eligible = true,
        .identity_verified = true, .exclusive = true, .stable = true, .read_safe = true,
        .writable = after.writable, .always_read_only = ro});
}
