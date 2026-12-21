// Exercise preference creation only in a private, unprivileged test directory.
#define main unused_control_main
#include "../../scripts/filesystems/ext4-control.c"

int preference(const char *root, const char *text, int save, int wrong_owner) {
    uuid_t id;
    if (!getuid() || geteuid() != getuid() || uuid_parse(text, id)) return POLICY_UNKNOWN;
    uid_t owner = getuid() + !!wrong_owner;
    return save ? remember_ext4(root, owner, id) : ext4_preference_at(root, owner, id);
}
