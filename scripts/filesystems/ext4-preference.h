#ifndef PORPOISE_EXT4_PREFERENCE_H
#define PORPOISE_EXT4_PREFERENCE_H

#include <fcntl.h>
#include <sys/stat.h>
#include <errno.h>
#include <unistd.h>
#include <uuid/uuid.h>

// A cloned UUID can only inherit a restriction. No label, device name,
// registry ID or user-supplied path is ever an authorization to write.
enum ext4_preference { POLICY_UNKNOWN, POLICY_DEFAULT, POLICY_READ_ONLY };
#define EXT4_SETTINGS "/private/var/db/app.porpoise.drives.ext4"

static inline int ext4_private_directory(int fd, uid_t owner) {
    struct stat s;
    return fd >= 0 && !fstat(fd, &s) && S_ISDIR(s.st_mode) &&
           s.st_uid == owner && (s.st_mode & 07777) == 0700;
}

// Reading the restriction must never modify the system or medium.
static inline enum ext4_preference ext4_preference_at(const char *root, uid_t owner, const uuid_t id) {
    if (uuid_is_null(id)) return POLICY_UNKNOWN;
    uuid_string_t key;
    uuid_unparse_lower(id, key);
    int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
    int dir = open(root, flags);
    if (dir < 0) return errno == ENOENT ? POLICY_DEFAULT : POLICY_UNKNOWN;
    enum ext4_preference state = POLICY_UNKNOWN;
    if (ext4_private_directory(dir, owner)) {
        int entry = openat(dir, key, flags);
        if (entry < 0) {
            if (errno == ENOENT) state = POLICY_DEFAULT;
        } else {
            if (ext4_private_directory(entry, owner)) state = POLICY_READ_ONLY;
            close(entry);
        }
    }
    close(dir);
    return state;
}
#endif
