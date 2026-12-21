// Test transport only. Link the real high-level filesystem drivers against this
// instead of the NFS server, so no host mounts or system registration occur.
#include <fuse.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>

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
    struct fuse_conn_info conn = {0};
    context.uid = getuid();
    context.gid = getgid();
    context.pid = getpid();
    if (driver->init) context.private_data = driver->init(&conn);
    const char *mode = getenv("PROBE_MODE");
    struct fuse_file_info fi = {0};
    char buf[8193];
    if (mode && !strcmp(mode, "write")) {
        fi.flags = O_CREAT | O_EXCL | O_RDWR;
        EXPECT(fread(buf, 1, sizeof(buf), stdin), sizeof(buf));
        EXPECT(driver->create(path, S_IFREG | 0600, &fi), 0);
        EXPECT(driver->write(path, buf, sizeof(buf), 0, &fi), sizeof(buf));
        EXPECT(driver->fsync(path, 0, &fi), 0);
    } else {
        fi.flags = O_RDONLY;
        EXPECT(driver->open(path, &fi), 0);
        EXPECT(driver->read(path, buf, sizeof(buf), 0, &fi), sizeof(buf));
        char extra;
        EXPECT(driver->read(path, &extra, 1, sizeof(buf), &fi), 0);
        FILE *out = fopen(getenv("PROBE_RESULT"), "wx");
        if (!out) exit(3);
        EXPECT(fwrite(buf, 1, sizeof(buf), out), sizeof(buf));
        EXPECT(fclose(out), 0);
    }
    EXPECT(driver->release(path, &fi), 0);
    if (driver->destroy) driver->destroy(context.private_data);
    return 0;
}
int fuse_main(int argc, char **argv, const struct fuse_operations *ops, void *data) {
    return fuse_loop(fuse_new(NULL, NULL, ops, sizeof(*ops), data));
}
