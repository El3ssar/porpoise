// Volisle v0.9.28 callback test. No path or device input.
#include "ntfs_bridge.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "Failed line %d: %s\n", __LINE__, #test); exit(1); } } while (0)
static unsigned char partition[64 * 1024 * 1024];
// Record whole callback writes in issue order. Replay each prefix on a fresh
// memory image. This models interruption between operations, not torn sectors.
static unsigned char baseline[sizeof partition], changes[sizeof partition];
static struct change { size_t offset, count; } events[4096];
static size_t used, writes, barriers;
static int writable;
static size_t flushed;
static unsigned failure, calls;
static int permanent;
static int failedBeforeClose, closing;

static int failed(void) {
    if (!failure) return 0;
    ++calls;
    if (calls == failure || (permanent && calls > failure)) {
        if (!closing) failedBeforeClose = 1;
        errno = EIO;
        return 1;
    }
    return 0;
}

static long long load(void *p, void *data, long long count, long long offset) {
    if (offset < 0 || count < 0 || offset > (long long)sizeof partition - count) return -1;
    memcpy(data, (unsigned char *)p + offset, count);
    return count;
}

static long long store(void *p, const void *data, long long count, long long offset) {
    CHECK(writable);
    CHECK(!failedBeforeClose);
    if (failed()) return -1;
    if (offset < 0 || count < 0 || offset > (long long)sizeof partition - count) return -1;
    memcpy((unsigned char *)p + offset, data, count);
    CHECK(writes < sizeof events / sizeof *events && (size_t)count <= sizeof changes - used);
    events[writes++] = (struct change){ (size_t)offset, (size_t)count };
    memcpy(changes + used, data, count);
    used += count;
    return count;
}

static int flush(void *p) {
    CHECK(p == partition);
    if (failed()) return -1;
    ++barriers;
    flushed = writes;
    return 0;
}

static void hibernation(nk_io io) {
    char err[256] = {0};
    unsigned char header[4096] = {'h', 'i', 'b', 'r'};
    memcpy(partition, baseline, sizeof partition);
    io.readonly = 0;
    writable = 1;
    nk_volume *v = nk_mount_io(&io, err, sizeof err);
    CHECK(v && !nk_create(v, "/", "hiberfil.sys"));
    CHECK(nk_write(v, "/hiberfil.sys", 0, sizeof header, header) == sizeof header);
    CHECK(!nk_sync(v) && !nk_umount(v));
    writable = 0;
    CHECK(nk_inspect(&io) == NK_CHECK_HIBERNATED);
    errno = 0;
    CHECK(!nk_mount_io(&io, err, sizeof err) && errno == EPERM);
}

// A clean dirty-bit inspection cannot override a failed final flush.
static void faultMatrix(nk_io io) {
    unsigned char data[65537];
    memset(data, 'a', sizeof data);
    for (failure = 1; failure <= 128; ++failure) {
        failedBeforeClose = 0;
        memcpy(partition, baseline, sizeof partition);
        used = writes = barriers = flushed = calls = 0;
        writable = 1;
        io.readonly = 0;
        char err[256] = {0};
        nk_volume *v = nk_mount_io(&io, err, sizeof err);
        CHECK(!!v == (calls < failure));
        if (!v) continue;
        int created = nk_create(v, "/", "doc");
        CHECK((created == 0) == (calls < failure));
        if (!created) {
            long long n = nk_write(v, "/doc", 0, sizeof data, data);
            CHECK((n == sizeof data) == (calls < failure));
        }
        for (int retry = 0; retry < 2; ++retry) {
            int rc = nk_sync(v);
            CHECK((rc == 0) == (calls < failure));
        }
        // A failure while clearing the owned dirty marker may require
        // restoring that marker. Prior I/O failures must stop all writes.
        closing = 1;
        int closed = nk_umount(v);
        closing = 0;
        CHECK((closed == 0) == (calls < failure));
        if (calls < failure) {
            CHECK(calls == failure - 1 && calls > 0);
            fprintf(stderr, "NTFS refused %u %s failures\n", calls, permanent ? "persistent" : "transient");
            return;
        }
    }
    CHECK(0);
}

int main(int argc, char **argv) {
    int handoff = argc == 2 && !strcmp(argv[1], "handoff");
    CHECK(argc == 1 || handoff);
    CHECK(geteuid() != 0 && getuid() == geteuid());
    CHECK(fread(partition, 1, sizeof partition, stdin) == sizeof partition);
    CHECK(getchar() == EOF && !ferror(stdin));
    nk_io io = { .ctx = partition, .pread = load, .pwrite = store,
                 .size = sizeof partition, .readonly = 1, .sync = flush };
    int status = nk_inspect(&io);
    fprintf(stderr, "Preflight %d\n", status);
    CHECK(status == 0 && writes == 0);
    char err[256] = {0};
    memcpy(baseline, partition, sizeof baseline);
    writable = 1;
    io.readonly = 0;
    nk_volume *v = nk_mount_io(&io, err, sizeof err);
    if (!v) fprintf(stderr, "Mount failed: %s\n", err);
    CHECK(v && writes > 0 && barriers > 0 && flushed == writes);
    if (handoff) {
        unsigned char data[8193];
        for (size_t i = 0; i < sizeof data; ++i) data[i] = (unsigned char)i;
        CHECK(!nk_mkdir(v, "/", "folder"));
        CHECK(!nk_create(v, "/folder", "pending"));
        CHECK(nk_write(v, "/folder/pending", 0, sizeof data, data) == sizeof data);
        CHECK(!nk_rename(v, "/folder/pending", "/folder", "renamed-ä.txt"));
        CHECK(!nk_sync(v) && !nk_umount(v) && flushed == writes);
        writable = 0;
        io.readonly = 1;
        CHECK(nk_inspect(&io) == NK_CHECK_CLEAN);
        CHECK(fwrite(partition, 1, sizeof partition, stdout) == sizeof partition && !fflush(stdout));
        return 0;
    }
    size_t opened = writes;
    unsigned char data[65537], got[65538];
    for (unsigned i = 0; i < sizeof data; ++i) data[i] = (unsigned char)(i * 13);
    CHECK(nk_create(v, "/", "pending") == 0);
    CHECK(nk_write(v, "/pending", 0, sizeof data, data) == sizeof data);
    CHECK(nk_rename(v, "/pending", "/", "document") == 0);
    CHECK(nk_create(v, "/", "pending") == 0);
    CHECK(nk_delete(v, "/pending") == 0);
    size_t beforeSync = barriers;
    CHECK(nk_sync(v) == 0);
    CHECK(barriers > beforeSync && flushed == writes);
    size_t beforeClose = barriers;
    size_t synced = writes;
    CHECK(nk_umount(v) == 0);
    CHECK(barriers > beforeClose && flushed == writes);
    writable = 0;
    io.readonly = 1;
    CHECK(nk_inspect(&io) == 0);
    v = nk_mount_io(&io, err, sizeof err);
    CHECK(v);
    CHECK(nk_read(v, "/document", 0, sizeof got, got) == sizeof data);
    CHECK(memcmp(got, data, sizeof data) == 0);
    nk_stat st;
    errno = 0;
    CHECK(nk_stat_path(v, "/pending", &st) == -1 && errno == ENOENT);
    CHECK(nk_umount(v) == 0);
    unsigned char *expected = malloc(sizeof partition);
    CHECK(expected);
    memcpy(expected, partition, sizeof partition);
    memcpy(partition, baseline, sizeof partition);
    size_t offset = 0, refused = 0;
    for (size_t i = 0; i < writes; ++i) {
        struct change event = events[i];
        memcpy(partition + event.offset, changes + offset, event.count);
        offset += event.count;
        status = nk_inspect(&io);
        if (i + 1 < writes) {
            CHECK(status == NK_CHECK_DIRTY || status == NK_CHECK_MARK_COPIES);
            // Ask for write access while the callback still traps any mutation.
            nk_io attempt = io;
            attempt.readonly = 0;
            errno = 0;
            CHECK(!nk_mount_io(&attempt, err, sizeof err) && errno == EPERM);
            ++refused;
        }
    }
    CHECK(!memcmp(expected, partition, sizeof partition));
    free(expected);
    CHECK(offset == used && status == NK_CHECK_CLEAN && synced > opened);
    fprintf(stderr, "Writes %zu, flushes %zu, refused %zu, open %zu, synced %zu\n",
            writes, barriers, refused, opened, synced);
    CHECK(fwrite(partition, 1, sizeof partition, stdout) == sizeof partition && !fflush(stdout));
    hibernation(io);
    faultMatrix(io);
    permanent = 1;
    faultMatrix(io);
}
