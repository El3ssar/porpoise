#ifndef PORPOISE_NTFS_POLICY_H
#define PORPOISE_NTFS_POLICY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Classification ABI shared by the read-only parser and access policy.
 * This is a recommendation, never permission to open a device for writes.
 * A repair candidate is ineligible for mounting, even on a healthy claim. */
enum ntfs_health {
    NTFS_UNKNOWN, HEALTHY, DIRTY, HIBERNATED, UNSUPPORTED, BAD_BACKUP_BOOT
};
enum ntfs_access { REFUSE, READ_ONLY, READ_WRITE };

struct ntfs_facts {
    enum ntfs_health health;
    bool eligible;
    bool identity_verified;
    bool exclusive;
    bool stable;
    bool read_safe;
    bool writable;
    bool paused;
    bool always_read_only;
    bool repair_safe;
};

enum ntfs_access ntfs_decide(struct ntfs_facts facts);
#endif
