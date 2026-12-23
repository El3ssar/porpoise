#include "ext4-preference.h"
#include <stdio.h>

// Only the explicit administrative control can remember a restriction.
// Atomic directory creation cannot relax a prior restriction. A failed
// operation is never reported as successful without independent readback.
static enum ext4_preference remember_ext4(const char *root, uid_t owner, const uuid_t id) {
    if (uuid_is_null(id) || (mkdir(root, 0700) && errno != EEXIST)) return POLICY_UNKNOWN;
    uuid_string_t key;
    uuid_unparse_lower(id, key);
    int dir = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dir < 0) return POLICY_UNKNOWN;
    int valid = ext4_private_directory(dir, owner) &&
                (!mkdirat(dir, key, 0700) || errno == EEXIST);
    close(dir);
    return valid ? ext4_preference_at(root, owner, id) : POLICY_UNKNOWN;
}

int main(int argc, char **argv) {
    uuid_t id;
    if (getuid() || geteuid() || argc != 2 || uuid_parse(argv[1], id)) return 2;
    if (remember_ext4(EXT4_SETTINGS, 0, id) != POLICY_READ_ONLY) return 1;
    puts("Always read-only recorded for this ext4 UUID. Mounting remains disabled.");
    return 0;
}
