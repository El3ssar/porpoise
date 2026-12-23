#include "ntfs-policy.h"

enum ntfs_access ntfs_decide(struct ntfs_facts f) {
    if (!f.eligible || !f.identity_verified || !f.exclusive || !f.stable ||
        !f.read_safe || f.paused || f.repair_safe)
        return REFUSE;

    switch (f.health) {
    case HEALTHY:
        return f.writable && !f.always_read_only ? READ_WRITE : READ_ONLY;
    case DIRTY:
    case HIBERNATED:
    case UNSUPPORTED:
        return READ_ONLY;
    default:
        return REFUSE;
    }
}
