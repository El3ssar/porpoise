// Hosted Mac only. Observe an Apple disk image, then hand the released
// regular file to the guest worker. Never open a device or run as root.
#define DRIVE_EVENTS_TEST
#define DRIVE_GUEST_TEST
#define DRIVE_GUEST_ARRIVAL
static int lockGuestImage(int ntfs);
#include "../../scripts/filesystems/drive-service.c"
#include <sys/sysctl.h>
#include <sys/file.h>
#include <stdlib.h>
#include <poll.h>
#include <CommonCrypto/CommonDigest.h>

static bool fingerprint(int fd, unsigned char *digest) {
    CC_SHA256_CTX hash;
    unsigned char block[65536];
    if (!CC_SHA256_Init(&hash)) return false;
    for (off_t pos = 0; pos < 67108864; pos += sizeof block) {
        if (pread(fd, block, sizeof block, pos) != sizeof block ||
            !CC_SHA256_Update(&hash, block, sizeof block)) return false;
    }
    return CC_SHA256_Final(digest, &hash);
}

static unsigned char expected[CC_SHA256_DIGEST_LENGTH];

// ntfs-3g takes a process-owned F_SETLK write lock on /dev/fd/0.
// Start that same lock in its process, after closing redundant descriptors.
// The descriptor and its lock survive exec. Never unlock for a handoff.
static int lockGuestImage(int ntfs) {
    struct flock whole = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
    unsigned char actual[CC_SHA256_DIGEST_LENGTH];
    if (ntfs ? fcntl(STDIN_FILENO, F_SETLK, &whole) : flock(STDIN_FILENO, LOCK_EX | LOCK_NB)) return 0;
    struct stat locked;
    if (fstat(STDIN_FILENO, &locked) || !S_ISREG(locked.st_mode) || locked.st_uid != getuid() ||
        locked.st_nlink != 1 || locked.st_size != 67108864) return 0;
    return identify(STDIN_FILENO) == (ntfs ? NTFS : EXT4) &&
           fingerprint(STDIN_FILENO, actual) && !memcmp(expected, actual, sizeof expected);
}

static DADiskRef observed;
static uint64_t mediaID;
static bool released, disappeared;
static FILE *reply;

static uint64_t registryID(DADiskRef disk) {
    io_service_t media = DADiskCopyIOMedia(disk);
    uint64_t id = 0;
    if (media) {
        IORegistryEntryGetRegistryEntryID(media, &id);
        IOObjectRelease(media);
    }
    return id;
}

static void appeared(DADiskRef disk, void *ctx) {
    CFDictionaryRef desc = DADiskCopyDescription(disk);
    if (!desc) return;
    CFNumberRef size = CFDictionaryGetValue(desc, kDADiskDescriptionMediaSizeKey);
    CFStringRef model = CFDictionaryGetValue(desc, kDADiskDescriptionDeviceModelKey);
    int64_t bytes = 0;
    bool candidate = size && CFNumberGetValue(size, kCFNumberSInt64Type, &bytes) &&
        bytes == 67108864 && model && CFEqual(model, CFSTR("Disk Image")) &&
        CFDictionaryGetValue(desc, kDADiskDescriptionMediaWholeKey) == kCFBooleanTrue &&
        CFDictionaryGetValue(desc, kDADiskDescriptionMediaWritableKey) == kCFBooleanFalse &&
        !CFDictionaryGetValue(desc, kDADiskDescriptionVolumePathKey);
    if (bytes == 67108864 && !candidate)
        fprintf(stderr, "64 MiB image did not satisfy observer requirements (model=%d whole=%d readonly=%d unmounted=%d)\n",
            model && CFEqual(model, CFSTR("Disk Image")),
            CFDictionaryGetValue(desc, kDADiskDescriptionMediaWholeKey) == kCFBooleanTrue,
            CFDictionaryGetValue(desc, kDADiskDescriptionMediaWritableKey) == kCFBooleanFalse,
            !CFDictionaryGetValue(desc, kDADiskDescriptionVolumePathKey));
    CFRelease(desc);
    if (!candidate) return;
    const char *name = DADiskGetBSDName(disk);
    if (observed || !name || !(mediaID = registryID(disk))) exit(4);
    observed = (DADiskRef)CFRetain(disk);
    fprintf(reply, "%s\n", name);
    fflush(reply);
}

static void gone(DADiskRef disk, void *ctx) {
    if (observed && CFEqual(observed, disk)) disappeared = true;
}

static void ejectDone(DADiskRef disk, DADissenterRef error, void *ctx) {
    if (error) fprintf(stderr, "Image release refused, status %d\n", DADissenterGetStatus(error));
    if (error || !CFEqual(observed, disk)) exit(5);
    released = true;
}

static void pump(void) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, true);
}

int main(int argc, char **argv) {
    char model[80] = {0};
    size_t length = sizeof model;
    if (argc != 3 || !getuid() || getuid() != geteuid() ||
        sysctlbyname("hw.model", model, &length, NULL, 0) || strncmp(model, "VirtualMac", 10) ||
        !getenv("RUNNER_ENVIRONMENT") || strcmp(getenv("RUNNER_ENVIRONMENT"), "github-hosted") ||
        !getenv("GITHUB_ACTIONS") || strcmp(getenv("GITHUB_ACTIONS"), "true")) return 1;
    const char *root = argv[1], *fs = argv[2];
    struct stat dir, before, after;
    char image[PATH_MAX], marker[PATH_MAX];
    if (strncmp(root, "/private/tmp/porpoise-guest-", strlen("/private/tmp/porpoise-guest-")) ||
        strlen(root) > 60 || strchr(root + strlen("/private/tmp/"), '/') ||
        lstat(root, &dir) || !S_ISDIR(dir.st_mode) || dir.st_uid != getuid() || (dir.st_mode & 077) ||
        (strcmp(fs, "ntfs") && strcmp(fs, "ext4"))) return 2;
    snprintf(image, sizeof image, "%s/%s", root, fs);
    snprintf(marker, sizeof marker, "%s/paused", root);
    if (lstat(image, &before) || !S_ISREG(before.st_mode) || before.st_uid != getuid() ||
        before.st_nlink != 1 || before.st_size != 67108864) return 3;
    int original = open(image, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
    if (original < 0 || fstat(original, &after) || after.st_dev != before.st_dev ||
        after.st_ino != before.st_ino || !fingerprint(original, expected)) return 3;
    close(original);
    reply = fdopen(dup(STDOUT_FILENO), "w");
    if (!reply || dup2(STDERR_FILENO, STDOUT_FILENO) < 0) return 3;
    DASessionRef session = DASessionCreate(NULL);
    if (!session) return 3;
    DARegisterDiskAppearedCallback(session, NULL, appeared, NULL);
    DARegisterDiskDisappearedCallback(session, NULL, gone, NULL);
    DASessionScheduleWithRunLoop(session, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    fprintf(reply, "ready\n");
    fflush(reply);
    alarm(45);
    while (!observed) pump();
    // The controller acknowledges only a unique match to its attach receipt.
    struct pollfd input = {.fd = STDIN_FILENO, .events = POLLIN};
    while (!disappeared && poll(&input, 1, 0) == 0) pump();
    if (disappeared || !(input.revents & POLLIN) || getchar() != 'Y') return 4;
    pump();
    if (disappeared) return 4;
    DADiskRef current = DADiskCreateFromBSDName(NULL, session, DADiskGetBSDName(observed));
    if (!current || registryID(current) != mediaID || registryID(observed) != mediaID) return 4;
    CFRelease(current);
    DADiskEject(observed, kDADiskEjectOptionDefault, ejectDone, NULL);
    while (!released || !disappeared) pump();
    alarm(0);
    DASessionUnscheduleFromRunLoop(session, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    CFRelease(session);
    CFRelease(observed);
    int fd = open(image, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0 || fstat(fd, &after) || after.st_dev != before.st_dev || after.st_ino != before.st_ino ||
        after.st_size != before.st_size || after.st_nlink != 1) return 6;
    enum format kind = identify(fd);
    if (kind != (!strcmp(fs, "ntfs") ? NTFS : EXT4)) return 6;
    if (!attachVolume(mediaID, "guest", fd, getuid(), getgid(), root, marker)) return 7;
    struct drive *d = lookup(mediaID);
    fprintf(reply, "%s\n", d->point);
    fflush(reply);
    while (d->pid > 0) {
        usleep(100000);
        update(d, false, getuid());
    }
    close(fd);
    return d->pid ? 8 : 0;
}
