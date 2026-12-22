// ExtBridge v0.9.3 core experiment. No device paths, OS mounts or FSKit.
// Capture streams whole synthetic partitions after individual writes. The runner pins the bytes.
#include <l2m/l2m.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Failed line %d: %s\n", __LINE__, #test); exit(1); } } while (0)
static unsigned char partition[64 * 1024 * 1024];
static l2m_fs *fs;
static int readOnly, capturing;
static unsigned captured;

// Single-threaded after the initial sync. Try both permanent and transient errors.
static unsigned failAt, calls;
static int transient;
static int offline(void) {
    if (!failAt) return 0;
    ++calls;
    return transient ? calls == failAt : calls >= failAt;
}

static int load(void *p, uint64_t offset, void *data, size_t count) {
    if (offset > sizeof partition || count > sizeof partition - offset) return -EIO;
    memcpy(data, (unsigned char *)p + offset, count);
    return 0;
}

static int store(void *p, uint64_t offset, const void *data, size_t count) {
    CHECK(!readOnly);
    if (offline()) return -EIO;
    if (offset > sizeof partition || count > sizeof partition - offset) return -EIO;
    memcpy((unsigned char *)p + offset, data, count);
    if (capturing) {
        CHECK(++captured <= 128);
        CHECK(fwrite(partition, 1, sizeof partition, stdout) == sizeof partition);
    }
    return 0;
}

static int flush(void *p) { return p == partition && !offline() ? 0 : -EIO; }

static void start(unsigned flags) {
    readOnly = !!(flags & L2M_MOUNT_RDONLY);
    l2m_dev dev = { .ctx = partition, .read = load, .write = store, .flush = flush,
                    .size = sizeof partition, .sector_size = 512 };
    char error[256] = {0};
    int result = l2m_mount(&dev, flags, &fs, error, sizeof error);
    if (result) fprintf(stderr, "mount: %d %s\n", result, error);
    CHECK(result == 0);
    CHECK(!!l2m_is_readonly(fs) == !!(flags & L2M_MOUNT_RDONLY));
}

static uint32_t create(const char *name) {
    uint32_t ino;
    CHECK(l2m_create(fs, L2M_ROOT_INO, name, strlen(name), S_IFREG | 0600, 501, 20, 0, &ino) == 0);
    return ino;
}

static void removeFile(const char *name, uint32_t ino) {
    int orphan = 0;
    CHECK(l2m_unlink(fs, L2M_ROOT_INO, name, strlen(name), 0, &orphan) == 0);
    if (orphan) CHECK(l2m_release(fs, ino) == 0);
}

static void saves(unsigned id, int verify) {
    char name[32], tmp[32];
    snprintf(name, sizeof name, "writer-%u", id);
    snprintf(tmp, sizeof tmp, "pending-%u", id);
    unsigned state = 217 + id;
    unsigned char data[65537], got[65538];
    const size_t sizes[] = {1, 511, 4096, 8193, 65537};
    for (unsigned step = 1; step <= 12; ++step) {
        size_t size = sizes[(step + id) % 5];
        for (size_t i = 0; i < size; ++i) {
            state = state * 1664525u + 1013904223u;
            data[i] = state >> 24;
        }
        uint32_t ino;
        if (!verify) {
            ino = create(tmp);
            CHECK(l2m_write(fs, ino, 0, data, size) == (int64_t)size);
            uint32_t old = 0;
            int orphan = 0;
            CHECK(l2m_rename(fs, L2M_ROOT_INO, tmp, strlen(tmp), L2M_ROOT_INO, name,
                             strlen(name), 0, &old, &orphan) == 0);
            if (orphan) CHECK(l2m_release(fs, old) == 0);
        } else if (step < 12) continue;
        CHECK(l2m_lookup(fs, L2M_ROOT_INO, tmp, strlen(tmp), &ino) == -ENOENT);
        CHECK(l2m_lookup(fs, L2M_ROOT_INO, name, strlen(name), &ino) == 0);
        CHECK(l2m_read(fs, ino, 0, got, size + 1) == (int64_t)size);
        CHECK(memcmp(got, data, size) == 0);
    }
}

static void *writer(void *arg) {
    saves(*(unsigned *)arg, 0);
    return NULL;
}

static void fill(void) {
    unsigned char data[65536];
    memset(data, 'x', sizeof data);
    uint32_t ino = create("full");
    uint64_t pos = 0;
    for (int i = 0; i < 1100; ++i) {
        int64_t n = l2m_write(fs, ino, pos, data, sizeof data);
        if (n == -ENOSPC) {
            CHECK(pos >= 48 * 1024 * 1024);
            removeFile("full", ino);
            CHECK(l2m_sync(fs) == 0);
            ino = create("retry");
            CHECK(l2m_write(fs, ino, 0, data, sizeof data) == sizeof data);
            CHECK(l2m_sync(fs) == 0);
            return;
        }
        if (n <= 0) fprintf(stderr, "write at %llu returned %lld\n", (unsigned long long)pos, (long long)n);
        CHECK(n > 0 && n <= (int64_t)sizeof data);
        pos += n;
    }
    CHECK(0);
}

// Capture each full write in one replacement transaction. The shell checks
// every prefix with e2fsprogs and the candidate on separate in-memory copies.
static void prepare(const char *name, const char *content) {
    uint32_t ino = create(name);
    CHECK(l2m_write(fs, ino, 0, content, strlen(content)) == (int64_t)strlen(content));
}

static void replacement(unsigned fault) {
    prepare("doc", "previous");
    prepare("pending", "complete");
    CHECK(l2m_sync(fs) == 0);
    uint32_t old = 0;
    int orphan = 0;
    capturing = !fault;
    failAt = fault;
    CHECK(l2m_rename(fs, L2M_ROOT_INO, "pending", 7, L2M_ROOT_INO, "doc", 3, 0, &old, &orphan) == 0);
    if (orphan) CHECK(l2m_release(fs, old) == 0);
    int first = l2m_sync(fs);
    if (fault) {
        CHECK(first == (calls >= fault ? -EIO : 0));
        int retry = l2m_sync(fs);
        if (first == -EIO && !retry) {
            fputs("Sync retry lost device error\n", stderr);
            exit(9);
        }
        CHECK(retry == (calls >= fault ? -EIO : 0));
        int timer = l2m_sync_if_older(fs, 0);
        CHECK(timer == (calls >= fault ? -EIO : 0));
        int closed = l2m_umount(fs);
        if (calls < fault) {
            CHECK(!first && !retry && !timer && !closed);
            return;
        }
        CHECK(closed == -EIO);
        CHECK(calls == fault);
        return;
    }
    CHECK(!first);
    capturing = 0;
    CHECK(captured > 0 && captured <= 128);
    CHECK(l2m_umount(fs) == 0);
    CHECK(!fflush(stdout));
}

int main(int argc, char **argv) {
    CHECK(argc == 2 && geteuid() != 0 && getuid() == geteuid());
    CHECK(fread(partition, 1, sizeof partition, stdin) == sizeof partition);
    CHECK(getchar() == EOF && !ferror(stdin));
    if (!strcmp(argv[1], "capture")) {
        start(0);
        replacement(0);
        return 0;
    }
    transient = !strcmp(argv[1], "transient");
    if (transient || !strcmp(argv[1], "fault")) {
        static unsigned char seed[sizeof partition];
        memcpy(seed, partition, sizeof seed);
        for (unsigned i = 1; i <= 128; ++i) {
            memcpy(partition, seed, sizeof seed);
            failAt = calls = 0;
            start(0);
            replacement(i);
            if (calls < i) {
                CHECK(i > 1 && calls == i - 1);
                fprintf(stderr, "Reported %u injected failures through close\n", calls);
                return 0;
            }
        }
        CHECK(0);
    }
    start(0);
    if (!strcmp(argv[1], "stress")) {
        pthread_t threads[4];
        unsigned ids[] = {1, 2, 3, 4};
        for (int i = 0; i < 4; ++i) CHECK(!pthread_create(&threads[i], NULL, writer, &ids[i]));
        for (int i = 0; i < 4; ++i) CHECK(!pthread_join(threads[i], NULL));
        CHECK(l2m_sync(fs) == 0);
        fill();
        CHECK(l2m_umount(fs) == 0);
        unsigned char *snapshot = malloc(sizeof partition);
        CHECK(snapshot);
        memcpy(snapshot, partition, sizeof partition);
        start(L2M_MOUNT_RDONLY);
        uint32_t ino;
        unsigned char got[65537];
        CHECK(l2m_lookup(fs, L2M_ROOT_INO, "full", 4, &ino) == -ENOENT);
        CHECK(l2m_lookup(fs, L2M_ROOT_INO, "retry", 5, &ino) == 0);
        CHECK(l2m_read(fs, ino, 0, got, sizeof got) == 65536);
        for (size_t i = 0; i < 65536; ++i) CHECK(got[i] == 'x');
        for (unsigned i = 1; i <= 4; ++i) saves(i, 1);
        CHECK(l2m_umount(fs) == 0);
        CHECK(memcmp(snapshot, partition, sizeof partition) == 0);
        free(snapshot);
    } else if (!strcmp(argv[1], "handoff")) {
        uint32_t folder, ino, replaced = 0;
        int orphan = 0;
        const char name[] = "renamed-ä.txt";
        unsigned char data[8193];
        for (size_t i = 0; i < sizeof data; ++i) data[i] = (unsigned char)i;
        CHECK(!l2m_create(fs, L2M_ROOT_INO, "folder", 6, S_IFDIR | 0700, 501, 20, 0, &folder));
        CHECK(!l2m_create(fs, folder, "pending", 7, S_IFREG | 0600, 501, 20, 0, &ino));
        CHECK(l2m_write(fs, ino, 0, data, sizeof data) == sizeof data);
        CHECK(!l2m_rename(fs, folder, "pending", 7, folder, name, strlen(name), 0, &replaced, &orphan));
        CHECK(!replaced && !orphan && !l2m_sync(fs));
        CHECK(!l2m_umount(fs));
    } else {
        CHECK(!strcmp(argv[1], "replay"));
        CHECK(l2m_umount(fs) == 0);
    }
    CHECK(fwrite(partition, 1, sizeof partition, stdout) == sizeof partition && !fflush(stdout));
    return 0;
}
