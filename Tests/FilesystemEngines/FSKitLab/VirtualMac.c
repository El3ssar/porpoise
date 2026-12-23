#include <string.h>
#include <sys/sysctl.h>

int is_virtual_mac(void) {
    char model[128] = {0};
    size_t size = sizeof model;
    return sysctlbyname("hw.model", model, &size, NULL, 0) == 0 &&
        !strncmp(model, "VirtualMac", 10);
}

#include <sys/mount.h>
int lab_disc_present(void) {
    struct statfs fs;
    const char *path = "/Volumes/PORPOISEPROBE";
    return statfs(path, &fs) == 0 && !strcmp(fs.f_mntonname, path) &&
        !strcmp(fs.f_fstypename, "cd9660") && (fs.f_flags & MNT_RDONLY);
}
