// Linked only to the fault-injection callback probe. Never a shipping engine.
#include <errno.h>
#include <ext2fs/ext2fs.h>

int probe_fail_flush;

errcode_t probe_flush(ext2_filsys fs, int flags) {
    if (probe_fail_flush && --probe_fail_flush == 0) {
        return EIO;
    }
    return ext2fs_flush2(fs, flags);
}

int probe_fail_close;

errcode_t probe_close(ext2_file_t file) {
    errcode_t status = ext2fs_file_close(file);
    if (probe_fail_close && !status) {
        probe_fail_close = 0;
        return EIO;
    }
    return status;
}
