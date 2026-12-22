// Laboratory entry point for the macFUSE build. No path arguments, device
// discovery or privileged operations. Accept only the empty Windows fixture.
#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

extern int guest_ntfs_main(int, char **);

int main(int argc, char **argv) {
    char model[80] = {0}, root[256], point[320], digest[65];
    const char prefix[] = "/private/tmp/porpoise-native-";
    size_t size = sizeof model;
    struct stat dir, media;
    int readonly = argc == 2 && !strcmp(argv[1], "--read-only");
    if ((!readonly && argc != 1) || getuid() == 0 || geteuid() != getuid() || getgid() != getegid() ||
        sysctlbyname("hw.model", model, &size, NULL, 0) || strncmp(model, "VirtualMac", 10) ||
        !getcwd(root, sizeof root) || strncmp(root, prefix, sizeof prefix - 1) ||
        strchr(root + sizeof prefix - 1, '/') || stat(".", &dir) || dir.st_uid != getuid() ||
        (dir.st_mode & 077)) return 10;

    int fd = open("image", (readonly ? O_RDONLY : O_RDWR) | O_NOFOLLOW | O_NONBLOCK);
    struct flock whole = {.l_type = readonly ? F_RDLCK : F_WRLCK, .l_whence = SEEK_SET};
    if (fd < 0 || fstat(fd, &media) || !S_ISREG(media.st_mode) || media.st_nlink != 1 ||
        media.st_size != 67108864 || media.st_uid != getuid() || (media.st_mode & 077) ||
        dup2(fd, STDIN_FILENO) < 0) return 11;
    if (fd != STDIN_FILENO) close(fd);
    if (fcntl(STDIN_FILENO, F_SETLK, &whole)) return 12;
    unsigned char block[65536], hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_CTX ctx;
    if (!CC_SHA256_Init(&ctx)) return 13;
    for (off_t pos = 0; pos < media.st_size; pos += sizeof block) {
        if (pread(STDIN_FILENO, block, sizeof block, pos) != sizeof block ||
            !CC_SHA256_Update(&ctx, block, sizeof block)) return 13;
    }
    if (!CC_SHA256_Final(hash, &ctx)) return 13;
    for (int i = 0; i < sizeof hash; ++i) snprintf(digest + i * 2, 3, "%02x", hash[i]);
    if (strcmp(digest, "8a72c4bbdfbd028927415e1bb9878459a2229766bb770ceb8bdfc6f63059e8e5")) return 14;
    snprintf(point, sizeof point, "%s/Fixture", root);
    if (mkdir(point, 0700)) return 15;
    char options[] = "no_detach,no_def_opts,norecover,sync,backend=fskit,local,nodev,nosuid,noexec,volname=PorpoiseNTFS";
    char ro[] = "ro,no_detach,no_def_opts,norecover,backend=fskit,local,nodev,nosuid,noexec,volname=PorpoiseNTFS";
    char *args[] = {"ntfs-3g", "/dev/fd/0", point, "-o", readonly ? ro : options, NULL};
    return guest_ntfs_main(5, args);
}
