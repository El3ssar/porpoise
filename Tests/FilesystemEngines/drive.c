#include <assert.h>
#define DRIVE_TEST
#include "../../scripts/filesystems/drive-service.c"

// Only accepts a private regular file, never a physical device or a root launch.
int main(int argc, char **argv) {
    if (!geteuid() || argc != 3) return 1;
    CFMutableDictionaryRef desc = CFDictionaryCreateMutable(NULL, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    assert(!eligible(desc));
    CFDictionarySetValue(desc, kDADiskDescriptionDeviceProtocolKey, CFSTR("USB"));
    CFDictionarySetValue(desc, kDADiskDescriptionMediaContentKey, CFSTR("Linux"));
    CFDictionarySetValue(desc, kDADiskDescriptionMediaLeafKey, kCFBooleanTrue);
    CFDictionarySetValue(desc, kDADiskDescriptionMediaWritableKey, kCFBooleanTrue);
    assert(!eligible(desc));
    CFDictionarySetValue(desc, kDADiskDescriptionDeviceInternalKey, kCFBooleanFalse);
    assert(eligible(desc));
    CFDictionarySetValue(desc, kDADiskDescriptionMediaContentKey, CFSTR("Microsoft Basic Data"));
    CFDictionarySetValue(desc, kDADiskDescriptionVolumeKindKey, CFSTR("ntfs"));
    assert(eligible(desc));
    CFDictionarySetValue(desc, kDADiskDescriptionVolumePathKey, CFSTR("/Volumes/Busy"));
    assert(!eligible(desc));
    CFDictionaryRemoveValue(desc, kDADiskDescriptionVolumePathKey);
    CFDictionarySetValue(desc, kDADiskDescriptionDeviceInternalKey, kCFBooleanTrue);
    assert(!eligible(desc));
    CFDictionarySetValue(desc, kDADiskDescriptionDeviceInternalKey, kCFBooleanFalse);
    CFDictionarySetValue(desc, kDADiskDescriptionMediaWritableKey, kCFBooleanFalse);
    assert(!eligible(desc));
    CFRelease(desc);
    int fd = open(argv[1], O_RDWR | O_NOFOLLOW | O_CLOEXEC);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_uid != getuid()) return 2;
    enum format fs = identify(fd);
    if (fs == UNKNOWN) return 3;
    pid_t pid = start(fd, fs, argv[2], getuid(), getgid());
    close(fd);
    if (pid <= 0) return 4;
    int status;
    if (waitpid(pid, &status, 0) != pid || status) return 5;
    return rmdir(argv[2]) ? 6 : 0;
}
