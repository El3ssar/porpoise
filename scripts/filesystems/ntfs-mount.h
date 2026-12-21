#ifndef PORPOISE_NTFS_MOUNT_H
#define PORPOISE_NTFS_MOUNT_H
#include "ntfs-policy.h"

/* An absent, unreadable or damaged store is not a default write preference.
 * Only explicit setup initializes the store. A serial can restrict access
 * across reconnects but cannot prove identity or grant access. */
bool ntfs_initialize_policy(const char *root);
bool ntfs_save_policy(const char *root, uint64_t serial, bool read_only);
bool ntfs_load_policy(const char *root, uint64_t serial, bool *read_only);

/* A generated-medium rehearsal, never a device opener or worker launcher.
 * Returns a policy recommendation only. The caller retains the two handles. */
struct ntfs_attachment {
    uint64_t registry;
    uint64_t serial;
    bool eligible, exclusive, writable, paused;
};
/* The synthetic caller supplies separate read-only opens. fstat alone
 * cannot distinguish a duplicated descriptor from an independent open. */
struct ntfs_discovery;
struct ntfs_discovery *ntfs_discover_fixture(const char *root, int discovery, struct ntfs_attachment before);
void ntfs_forget_fixture(struct ntfs_discovery *d);
enum ntfs_access ntfs_rehearse_mount(const char *root, struct ntfs_discovery *d,
                                     int handoff, struct ntfs_attachment after);
#endif
