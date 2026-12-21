// Exercise the pinned NFS handlers in memory. No server, worker or mount.
#include "nfs4_ops.c"
#include <assert.h>

static int writes, barriers, failure;

static int record_write(const char *path, const char *data, size_t count,
                        off_t offset, struct fuse_file_info *fi) {
    assert(!strcmp(path, "/document") && count == 1 && data[0] == 42 && !offset);
    writes++;
    return 1;
}

static int attribute(const char *path, const char *name, const char *data,
                     size_t count, int flags, uint32_t position) {
    assert(!strcmp(path, "/document") && !strcmp(name, "user.test"));
    assert(count == 1 && data[0] == 42 && !position);
    return 0;
}

static int barrier(const char *path, int datasync, struct fuse_file_info *fi) {
    assert(!strcmp(path, "/") && !datasync && !fi->fh);
    barriers++;
    return failure;
}

int main(void) {
    struct fuse_operations ops = {.write = record_write, .setxattr = attribute, .fsync = barrier};
    darwinfuse_config_t config = {.ops = &ops, .inode_table = dfuse_itable_create()};
    nfs4_conn_state_t conn = {.lock = PTHREAD_MUTEX_INITIALIZER};
    nfs4_request_ctx_t ctx = {0};
    assert(config.inode_table);
    dfuse_ino_t ino = dfuse_itable_get_or_create(config.inode_table, "/document");
    dfuse_ino_t dir = dfuse_itable_get_attrdir(config.inode_table, ino);
    dfuse_ino_t attr = dfuse_itable_get_namedattr(config.inode_table, dir, "user.test");
    assert(ino && dir && attr);
    fh_set_ino(ctx.current_fh, &ctx.current_fh_len, ino);
    uint8_t input[36] = {0}, output[64];
    input[31] = 1;
    input[32] = 42;
    for (int i = 0; i < 4; ++i) {
        failure = i == 1 ? -EIO : i == 2 ? -ENOSPC : 0;
        if (i == 3) ops.fsync = NULL;
        uint32_t expected = i == 0 ? NFS4_OK : i == 2 ? NFS4ERR_NOSPC : NFS4ERR_IO;
        xdr_buf_t req, rep;
        xdr_init(&req, input, sizeof(input));
        xdr_init(&rep, output, sizeof(output));
        assert(handle_write(&config, &conn, &ctx, &req, &rep) == expected);
        assert(rep.pos == (i ? 0 : 16));
        assert(writes == i + 1);
        xdr_init(&req, input, 12);
        xdr_init(&rep, output, sizeof(output));
        assert(handle_commit(&config, &conn, &ctx, &req, &rep) == expected);
        assert(rep.pos == (i ? 0 : 8));
        fh_set_ino(ctx.current_fh, &ctx.current_fh_len, attr);
        xdr_init(&req, input, sizeof(input));
        xdr_init(&rep, output, sizeof(output));
        assert(handle_write(&config, &conn, &ctx, &req, &rep) == expected);
        assert(rep.pos == (i ? 0 : 16));
        assert(barriers == (i < 3 ? 3 * (i + 1) : 9));
        fh_set_ino(ctx.current_fh, &ctx.current_fh_len, ino);
    }
    pthread_mutex_destroy(&conn.lock);
    dfuse_itable_destroy(config.inode_table);
    puts("NFS WRITE and COMMIT barriers passed");
    return 0;
}
