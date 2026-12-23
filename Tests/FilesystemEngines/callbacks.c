// Test transport only. Link the real high-level filesystem drivers against this
// instead of the NFS server, so no host mounts or system registration occur.
#include <fuse.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <errno.h>

static struct fuse_context context;
static const struct fuse_operations *driver;
static char placeholder;
struct fuse_context *fuse_get_context(void) { return &context; }
int fuse_version(void) { return FUSE_VERSION; }
struct fuse_chan *fuse_mount(const char *p, struct fuse_args *a) { return (void *)&placeholder; }
struct fuse *fuse_new(struct fuse_chan *c, struct fuse_args *a, const struct fuse_operations *ops,
                      size_t size, void *data) {
    driver = ops;
    context.private_data = data;
    return (void *)&placeholder;
}
struct fuse_session *fuse_get_session(struct fuse *f) { return (void *)&placeholder; }
int fuse_set_signal_handlers(struct fuse_session *s) { return 0; }
void fuse_unmount(const char *p, struct fuse_chan *c) {}
void fuse_destroy(struct fuse *f) {}

#define EXPECT(call, expected) do { int rc = (call); if (rc != (expected)) { \
    fprintf(stderr, "%s returned %d (expected %d)\n", #call, rc, (int)(expected)); exit(2); \
} } while (0)

int fuse_loop(struct fuse *f) {
    const char *path = "/porpoise-ä.txt";
    const char *moved = "/folder/renamed-ä.txt";
    struct fuse_conn_info conn = {0};
    context.uid = getuid();
    context.gid = getgid();
    context.pid = getpid();
    if (driver->init) context.private_data = driver->init(&conn);
    const char *mode = getenv("PROBE_MODE");
    if (mode && !strcmp(mode, "loop-error")) return -1;
    if (mode && !strcmp(mode, "volume-error")) {
        driver->destroy(context.private_data);
        return 0;
    }
    struct fuse_file_info fi = {0};
    char buf[8193];
#ifdef EXT4_FLUSH_FAULT
    if (mode && (!strcmp(mode, "flush-error") || !strcmp(mode, "shutdown-error") ||
                 !strcmp(mode, "close-error"))) {
        extern int probe_fail_flush, probe_fail_close;
        fi.flags = O_CREAT | O_EXCL | O_RDWR;
        EXPECT(fread(buf, 1, sizeof(buf), stdin), sizeof(buf));
        EXPECT(driver->create(path, S_IFREG | 0600, &fi), 0);
        int close_error = !strcmp(mode, "close-error");
        probe_fail_close = close_error;
        EXPECT(driver->write(path, buf, sizeof(buf), 0, &fi), close_error ? -EIO : (int)sizeof(buf));
        EXPECT(probe_fail_close, 0);
        struct fuse_file_info volume = {0};
        if (!strcmp(mode, "shutdown-error")) {
            EXPECT(driver->release(path, &fi), 0);
            probe_fail_flush = 2;
        } else {
            probe_fail_flush = !close_error;
            EXPECT(driver->fsync("/", 0, &volume), -EIO);
            EXPECT(probe_fail_flush, 0);
            EXPECT(driver->fsync("/", 0, &volume), -EIO);
            EXPECT(driver->release(path, &fi), 0);
        }
        driver->destroy(context.private_data);
        EXPECT(probe_fail_flush, 0);
        return 0;
    }
#endif
    if (mode && (!strcmp(mode, "write") || !strcmp(mode, "interrupted"))) {
        fi.flags = O_CREAT | O_EXCL | O_RDWR;
        EXPECT(fread(buf, 1, sizeof(buf), stdin), sizeof(buf));
        EXPECT(driver->create(path, S_IFREG | 0600, &fi), 0);
        EXPECT(driver->write(path, buf, sizeof(buf), 0, &fi), sizeof(buf));
        EXPECT(driver->fsync(path, 0, &fi), 0);
        struct fuse_file_info volume = {0};
        EXPECT(driver->fsync("/", 0, &volume), 0);
        if (!strcmp(mode, "interrupted")) _exit(73);
    } else if (mode && !strcmp(mode, "rename")) {
        EXPECT(driver->mkdir("/folder", 0700), 0);
        EXPECT(driver->rename(path, moved), 0);
    } else if (mode && (!strcmp(mode, "read") || !strcmp(mode, "verify"))) {
        if (!strcmp(mode, "verify")) {
            struct stat st = {0};
            EXPECT(driver->getattr(path, &st), -ENOENT);
            // A read-only reopen must reject mutations, even on an otherwise
            // writable scratch file. The parent compares the complete image.
            struct fuse_file_info writing = {.flags = O_RDWR};
            EXPECT(driver->open(moved, &writing), -EROFS);
            writing.flags = O_RDONLY | O_TRUNC;
            EXPECT(driver->open(moved, &writing), -EROFS);
            writing.flags = O_CREAT | O_EXCL | O_RDWR;
            EXPECT(driver->create("/readonly-check", S_IFREG | 0600, &writing), -EROFS);
            EXPECT(driver->mkdir("/readonly-check", 0700), -EROFS);
            EXPECT(driver->rename(moved, path), -EROFS);
            EXPECT(driver->getattr(path, &st), -ENOENT);
            path = moved;
            EXPECT(driver->unlink(moved), -EROFS);
            EXPECT(driver->truncate(moved, 0), -EROFS);
            EXPECT(driver->getattr("/readonly-check", &st), -ENOENT);
        }
        fi.flags = O_RDONLY;
        EXPECT(driver->open(path, &fi), 0);
        if (!strcmp(mode, "verify")) {
            EXPECT(driver->write(path, "x", 1, 0, &fi), -EROFS);
            EXPECT(driver->ftruncate(path, 0, &fi), -EROFS);
        }
        EXPECT(driver->read(path, buf, sizeof(buf), 0, &fi), sizeof(buf));
        char extra;
        EXPECT(driver->read(path, &extra, 1, sizeof(buf), &fi), 0);
        FILE *out = fopen(getenv("PROBE_RESULT"), "wx");
        if (!out) exit(3);
        EXPECT(fwrite(buf, 1, sizeof(buf), out), sizeof(buf));
        EXPECT(fclose(out), 0);
    } else {
        exit(4);
    }
    if (strcmp(mode, "rename")) EXPECT(driver->release(path, &fi), 0);
    if (driver->destroy) driver->destroy(context.private_data);
    return 0;
}
int fuse_main(int argc, char **argv, const struct fuse_operations *ops, void *data) {
    return fuse_loop(fuse_new(NULL, NULL, ops, sizeof(*ops), data));
}
