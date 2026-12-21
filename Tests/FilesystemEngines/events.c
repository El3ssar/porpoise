// Feed simulated device events through the same admission and cleanup code as
// the daemon. Never compile this input channel into the installed service.
#define DRIVE_EVENTS_TEST
#include "../../scripts/filesystems/drive-service.c"
#include <assert.h>

int main(int argc, char **argv) {
    if (argc != 2 || !getuid()) return 1;
    const char *root = argv[1];
    struct stat st;
    if (lstat(root, &st) || !S_ISDIR(st.st_mode) || st.st_uid != getuid() || (st.st_mode & 077)) return 2;
    char marker[PATH_MAX];
    snprintf(marker, sizeof marker, "%s/paused", root);
    FILE *responses = fdopen(dup(STDOUT_FILENO), "w");
    assert(responses && dup2(STDERR_FILENO, STDOUT_FILENO) >= 0);
    char event[16];
    unsigned id;
    while (scanf("%15s %u", event, &id) == 2 && id) {
        struct drive *d = lookup(id);
        if (!strcmp(event, "ntfs") || !strcmp(event, "ext4")) {
            CFMutableDictionaryRef desc = CFDictionaryCreateMutable(NULL, 0,
                &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            CFDictionarySetValue(desc, kDADiskDescriptionDeviceProtocolKey, CFSTR("USB"));
            CFDictionarySetValue(desc, kDADiskDescriptionMediaContentKey,
                !strcmp(event, "ntfs") ? CFSTR("Windows_NTFS") : CFSTR("Linux"));
            CFDictionarySetValue(desc, kDADiskDescriptionMediaLeafKey, kCFBooleanTrue);
            CFDictionarySetValue(desc, kDADiskDescriptionMediaWritableKey, kCFBooleanTrue);
            CFDictionarySetValue(desc, kDADiskDescriptionDeviceInternalKey, kCFBooleanFalse);
            assert(eligible(desc));
            CFRelease(desc);
            char file[PATH_MAX];
            snprintf(file, sizeof file, "%s/%s", root, event);
            int fd = open(file, O_RDWR | O_CLOEXEC | O_NOFOLLOW);
            if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_uid != getuid()) return 3;
            attachVolume(id, "disk99s1", fd, getuid(), getgid(), root, marker);
            close(fd);
        } else if (d) {
            update(d, !strcmp(event, "gone"), !strcmp(event, "logout") ? 0 : getuid());
        }
        d = lookup(id);
        fprintf(responses, "%d\n", d ? d->pid : -1);
        fflush(responses);
    }
    return 0;
}
