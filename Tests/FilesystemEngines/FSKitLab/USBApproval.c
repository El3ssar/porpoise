// Disposable VirtualMac only. Defer one automatic mount to let the lab
// request protected options. The package trial waits for ordinary ejection.
#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <pwd.h>
#include <poll.h>
#include <signal.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <stdlib.h>
#include <DiskArbitration/DiskArbitration.h>
#include <IOKit/IOKitLib.h>
#include <stdio.h>
#include <unistd.h>
#include "VirtualMac.c"

static uint64_t matched;
static bool ntfs;
static char partition[32];
static bool fixture(DADiskRef disk);

static bool geometry(DADiskRef disk, bool whole, bool mounted) {
    CFDictionaryRef d = DADiskCopyDescription(disk);
    if (!d) return false;
    CFNumberRef size = CFDictionaryGetValue(d, kDADiskDescriptionMediaSizeKey);
    CFStringRef content = CFDictionaryGetValue(d, kDADiskDescriptionMediaContentKey);
    CFStringRef bus = CFDictionaryGetValue(d, kDADiskDescriptionDeviceProtocolKey);
    int64_t bytes = 0;
    bool ok = size && CFNumberGetValue(size, kCFNumberSInt64Type, &bytes) &&
        bytes == (whole ? 71303168 : 67108864) &&
        bus && CFEqual(bus, CFSTR("USB")) &&
        content && CFEqual(content, whole ? CFSTR("FDisk_partition_scheme") : ntfs ? CFSTR("Windows_NTFS") : CFSTR("Linux")) &&
        CFDictionaryGetValue(d, kDADiskDescriptionMediaWholeKey) == (whole ? kCFBooleanTrue : kCFBooleanFalse) &&
        CFDictionaryGetValue(d, kDADiskDescriptionDeviceInternalKey) == kCFBooleanFalse &&
        CFDictionaryGetValue(d, kDADiskDescriptionMediaWritableKey) == kCFBooleanTrue &&
        (CFDictionaryGetValue(d, kDADiskDescriptionVolumePathKey) != NULL) == mounted;
    CFRelease(d);
    return ok;
}

static uint64_t identity(DADiskRef disk, bool mounted) {
    if (!geometry(disk, false, mounted)) return 0;
    DADiskRef parent = DADiskCopyWholeDisk(disk);
    if (!parent) return 0;
    bool ok = geometry(parent, true, false);
    CFRelease(parent);
    if (!ok) return 0;
    io_service_t media = DADiskCopyIOMedia(disk);
    if (!media) return 0;
    uint64_t id = 0;
    kern_return_t result = IORegistryEntryGetRegistryEntryID(media, &id);
    IOObjectRelease(media);
    return result == KERN_SUCCESS ? id : 0;
}

static DADissenterRef deferMount(DADiskRef disk, void *context) {
    (void)context;
    if (matched || !fixture(disk)) return NULL;
    uint64_t id = identity(disk, false);
    const char *name = DADiskGetBSDName(disk);
    if (!id || !name || strlen(name) >= sizeof partition || strncmp(name, "disk", 4) ||
        strspn(name + 4, "0123456789s") != strlen(name + 4)) return NULL;
    DADissenterRef refusal = DADissenterCreate(NULL, kDAReturnBusy, CFSTR("Disposable USB fixture"));
    if (refusal) {
        matched = id;
        strlcpy(partition, name, sizeof partition);
    }
    if (ntfs && refusal) {
        CFRelease(refusal);
        return NULL;
    }
    return refusal;
}

static int status;
static void done(DADiskRef disk, DADissenterRef error, void *ctx) {
    (void)disk;
    (void)ctx;
    if (error) fprintf(stderr, "Disk Arbitration refused operation 0x%x\n", DADissenterGetStatus(error));
    status = error ? -1 : 1;
}

static bool waitForReply(void) {
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 30;
    while (!status && CFAbsoluteTimeGetCurrent() < end)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, true);
    bool ok = status == 1;
    status = 0;
    return ok;
}

static bool fixture(DADiskRef disk) {
    CFDictionaryRef d = DADiskCopyDescription(disk);
    if (!d) return false;
    CFUUIDRef uuid = CFDictionaryGetValue(d, kDADiskDescriptionVolumeUUIDKey);
    CFUUIDRef expected = CFUUIDCreateFromString(NULL, CFSTR("891913EA-B0B8-4A81-900A-75F58B1F1656"));
    CFStringRef label = CFDictionaryGetValue(d, kDADiskDescriptionVolumeNameKey);
    bool ok = label && CFEqual(label, CFSTR("PorpoiseLabExt")) && uuid && expected && CFEqual(expected, uuid);
    if (ntfs) ok = label && CFEqual(label, CFSTR("Fixture"));
    if (expected) CFRelease(expected);
    CFRelease(d);
    return ok;
}


enum { IMAGE_MISMATCH = 8, ACCESS_DENIED = 21, IMAGE_UNREADABLE = 22 };

static int readFailure(int error) {
    return error == EACCES || error == EPERM ? ACCESS_DENIED : IMAGE_UNREADABLE;
}

static int verifyImage(const char *path, size_t size, const char *pin, bool exclusive) {
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (exclusive ? O_EXCL : 0));
    if (fd < 0) return readFailure(errno);
    struct stat st;
    bool ok = !fstat(fd, &st) && S_ISBLK(st.st_mode);
    CC_SHA256_CTX hash;
    unsigned char data[65536], digest[CC_SHA256_DIGEST_LENGTH];
    ok = ok && CC_SHA256_Init(&hash);
    for (size_t i = 0; ok && i < size; i += sizeof data) {
        // FSKit may hold the mounted partition device busy. For the preflight
        // read its exact bytes through the already hash-pinned MBR layout.
        // After release both device nodes must pass exclusive verification.
        off_t base = !exclusive && size == (64 << 20) ? 1048576 : 0;
        ssize_t count = pread(fd, data, sizeof data, base + i);
        if (count != sizeof data) {
            int failure = count < 0 ? readFailure(errno) : IMAGE_UNREADABLE;
            close(fd);
            return failure;
        }
        ok = CC_SHA256_Update(&hash, data, sizeof data);
    }
    close(fd);
    if (!ok || !CC_SHA256_Final(digest, &hash)) return IMAGE_UNREADABLE;
    char actual[65];
    for (size_t i = 0; i < sizeof digest; ++i) snprintf(actual + 2*i, 3, "%02x", digest[i]);
    return strcmp(actual, pin) ? IMAGE_MISMATCH : 0;
}

typedef int (*ImageReader)(const char *, size_t, const char *, bool);
static int verifyImages(const char *whole, const char *dev, bool exclusive, ImageReader reader) {
    const char *framed = ntfs ? "2b3321ff64786a4e84dca36d8b52ceee464b4c014ac9e98ec9b86bdb20dad107"
                              : "25b2cb4d241a9be8a59502360237f27d7483baa99d235c7ce0925130d333fbc7";
    const char *seed = ntfs ? "8a72c4bbdfbd028927415e1bb9878459a2229766bb770ceb8bdfc6f63059e8e5"
                            : "ef96dd97f9e4e2a241c5c2875d7836b0c27937fd9cf3186777c375032c4d0add";
    int result = reader(whole, 68 << 20, framed, exclusive);
    return result ? result : reader(exclusive ? dev : whole, 64 << 20, seed, exclusive);
}

static int verifyAfterRelease(const char *whole, const char *dev, ImageReader reader) {
    int result = verifyImages(whole, dev, true, reader);
    return result && ntfs ? 23 : result;
}

static char uidEnv[64], gidEnv[64], userEnv[256];

static bool invoke(const char *path, const char *const arguments[]) {
    pid_t pid = fork();
    if (!pid) {
        char *const env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C", uidEnv, gidEnv, userEnv, NULL};
        int input = open("/dev/null", O_RDONLY);
        if (input < 0 || dup2(input, STDIN_FILENO) < 0) _exit(126);
        if (dup2(STDERR_FILENO, STDOUT_FILENO) < 0) _exit(126);
        execve(path, (char *const *)arguments, env);
        _exit(127);
    }
    int result;
    if (pid <= 0) return false;
    for (unsigned i = 0; ; ++i) {
        if (i && i % 600 == 0) {
            fprintf(stderr, "Child delayed, leave USB connected. Waiting for completion.\n");
            // Never interrupt a mount. Reap only our read-only verifier on timeout.
            if (strcmp(path, "/sbin/mount")) {
                kill(pid, SIGTERM);
                while (waitpid(pid, &result, 0) < 0 && errno == EINTR) {}
                return false;
            }
        }
        pid_t rc = waitpid(pid, &result, WNOHANG);
        if (rc == pid) return WIFEXITED(result) && !WEXITSTATUS(result);
        if (rc < 0 && errno != EINTR) return false;
        usleep(100000);
    }
}

#ifdef PORPOISE_PACKAGE_TRIAL
#define PROVIDER_ROOT "/Applications/Porpoise Drivers/"
#else
#define PROVIDER_ROOT "/Applications/"
#endif

static bool provider(void) {
    const char *app = ntfs ? PROVIDER_ROOT "Volisle.app" : PROVIDER_ROOT "ExtBridge.app";
    const char *pin = ntfs ? "-R=anchor apple generic and cdhash H\"fd180e43f450806157ca667c5b0c3ae00f836dc7\""
                           : "-R=anchor apple generic and cdhash H\"9c4e465ace25a41abdd4b058b5894317abcf2faf\"";
    const char *plugin = ntfs ? PROVIDER_ROOT "Volisle.app/Contents/Extensions/VolisleFS.appex"
                              : PROVIDER_ROOT "ExtBridge.app/Contents/Extensions/ExtBridgeFS.appex";
    const char *module = ntfs ? "-R=anchor apple generic and cdhash H\"8067d4f344a07d5df33587f89912e7c86e2a8c10\""
                              : "-R=anchor apple generic and cdhash H\"ff7d15c9a6bd74c52ac8315ea7b3c985d9c63ff5\"";
    return invoke("/usr/bin/codesign", (const char*[]){"codesign","--verify","--strict","--deep",
                                                       "--arch","arm64",module,plugin,NULL}) &&
        invoke("/usr/bin/codesign", (const char*[]){"codesign","--verify","--strict","--deep",
                                                       "--arch","arm64",pin,app,NULL});
}

static void removeMountDirectory(const char *point, const struct stat *created) {
    struct stat current;
    if (!lstat(point, &current) && S_ISDIR(current.st_mode) &&
        current.st_dev == created->st_dev && current.st_ino == created->st_ino)
        (void)rmdir(point);
}

static bool sameLabUser(const struct stat *before) {
    struct stat now;
    return is_virtual_mac() && lab_disc_present() && !stat("/dev/console", &now) &&
        S_ISCHR(now.st_mode) && now.st_uid == before->st_uid && now.st_gid == before->st_gid;
}

#ifdef PORPOISE_PACKAGE_TRIAL
// A root-owned, live write lock distinguishes a verified mount from a stale
// record after an interrupted service. Only the guest test client reads it.
static const char *approvalPath(void) {
    return ntfs ? "/private/var/run/app.porpoise.lab.ntfs" : "/private/var/run/app.porpoise.lab.ext4";
}

static int record(char *buf, const struct statfs *fs, uint64_t media, uid_t user) {
    return snprintf(buf, 128, "%llu %u %d %d %s\n", (unsigned long long)media, user,
        fs->f_fsid.val[0], fs->f_fsid.val[1], fs->f_mntfromname);
}

static int publish(const struct statfs *fs, uid_t user) {
    char buf[128];
    int n = record(buf, fs, matched, user);
    if (n <= 0 || n >= 128) return -1;
    int fd = open(approvalPath(), O_CREAT | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0644);
    if (fd < 0) return -1;
    struct stat st;
    struct flock lock = { .l_type = F_WRLCK, .l_whence = SEEK_SET };
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_uid || st.st_nlink != 1 ||
        (st.st_mode & 022) || fcntl(fd, F_SETLK, &lock) || ftruncate(fd, 0) ||
        write(fd, buf, n) != n) {
        close(fd);
        return -1;
    }
    return fd;
}

static int checkApproval(const char *format) {
    ntfs = !strcmp(format, "ntfs");
    if ((!ntfs && strcmp(format, "ext4")) || getuid() < 501 || geteuid() != getuid() ||
        !is_virtual_mac() || !lab_disc_present()) return 1;
    int fd = open(approvalPath(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    struct stat st, console;
    struct statfs fs;
    const char *point = ntfs ? "/Volumes/PorpoiseWindows" : "/Volumes/PorpoiseExt";
    unsigned flags = MNT_NODEV | MNT_NOSUID | MNT_NOEXEC | MNT_LOCAL | (ntfs ? 0 : MNT_JOURNALED);
    if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_uid || (st.st_mode & 022) ||
        st.st_nlink != 1 || stat("/dev/console", &console) || console.st_uid != getuid() ||
        statfs(point, &fs) || strcmp(fs.f_mntonname, point) ||
        strcmp(fs.f_fstypename, ntfs ? "volisle" : "extbridge") ||
        (fs.f_flags & (flags | MNT_DONTBROWSE | MNT_RDONLY)) != flags ||
        strncmp(fs.f_mntfromname, "/dev/disk", 9)) return 1;
    DASessionRef session = DASessionCreate(NULL);
    if (!session) return 1;
    DADiskRef disk = DADiskCreateFromBSDName(NULL, session, fs.f_mntfromname + 5);
    uint64_t media = disk ? identity(disk, true) : 0;
    char actual[128], expected[128];
    int n = record(expected, &fs, media, getuid());
    struct flock lock = { .l_type = F_RDLCK, .l_whence = SEEK_SET };
    if (!media || n <= 0 || n >= 128 || read(fd, actual, sizeof actual) != n ||
        memcmp(actual, expected, n) || fcntl(fd, F_GETLK, &lock) || lock.l_type != F_WRLCK) return 1;
    puts(fs.f_mntfromname + 5);
    return 0;
}

static bool confirmedGone(const char *point, const char *dev) {
    struct statfs *all = NULL;
    int count = getmntinfo(&all, MNT_NOWAIT);
    if (count < 1 || !all) return false;
    for (int i = 0; i < count; ++i)
        if (!strcmp(all[i].f_mntonname, point) || !strcmp(all[i].f_mntfromname, dev)) return false;
    struct statfs info;
    if (statfs(point, &info)) return errno == ENOENT;
    return strcmp(info.f_mntonname, point) && strcmp(info.f_mntfromname, dev);
}
#endif

static int releaseOriginal(DADiskRef disk, const struct stat *console) {
    if (!sameLabUser(console) || identity(disk, true) != matched) return 18;
    DADiskUnmount(disk, kDADiskUnmountOptionDefault, done, NULL);
    return waitForReply() ? 0 : 19;
}

static int verifyBeforeRelease(const char *whole, const char *source, DADiskRef disk,
                               const struct stat *console, ImageReader reader,
                               int (*release)(DADiskRef, const struct stat *)) {
    int check = verifyImages(whole, source, false, reader);
    return check ? check : release(disk, console);
}

int main(int argc, char **argv) {
#ifdef PORPOISE_PACKAGE_TRIAL
    if (argc == 3 && !strcmp(argv[1], "check")) return checkApproval(argv[2]);
#endif
    if (getuid() || geteuid() || !is_virtual_mac() || !lab_disc_present() || argc != 2 || chdir("/")) return 1;
    ntfs = !strcmp(argv[1], "ntfs");
    struct stat console;
    if (stat("/dev/console", &console) || !S_ISCHR(console.st_mode) || console.st_uid < 501) return 9;
    struct passwd *account = getpwuid(console.st_uid);
    if (!account || !account->pw_name || strlen(account->pw_name) > 200) return 9;
    snprintf(uidEnv, sizeof uidEnv, "SUDO_UID=%u", console.st_uid);
    snprintf(gidEnv, sizeof gidEnv, "SUDO_GID=%u", account->pw_gid);
    snprintf(userEnv, sizeof userEnv, "SUDO_USER=%s", account->pw_name);
    if ((!ntfs && strcmp(argv[1], "ext4")) || !provider()) return 2;
    DASessionRef session = DASessionCreate(NULL);
    if (!session) return 3;
    DARegisterDiskMountApprovalCallback(session, NULL, deferMount, NULL);
    DASessionScheduleWithRunLoop(session, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    fprintf(stderr, "Waiting for synthetic %s USB\n", argv[1]);
#ifdef PORPOISE_PACKAGE_TRIAL
    // Keep approval registered while idle. Periodic process restarts could miss
    // a hotplug and leave macOS to pick its own mount options.
    while (!matched && sameLabUser(&console))
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1, true);
#else
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 180;
    while (!matched && CFAbsoluteTimeGetCurrent() < end)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, true);
#endif
    if (!matched) { fprintf(stderr, "No matching USB fixture\n"); return 4; }
    DAUnregisterCallback(session, deferMount, NULL);
    sleep(5);
    DADiskRef disk = DADiskCreateFromBSDName(NULL, session, partition);
    if (ntfs) {
        if (!disk || identity(disk, true) != matched) return 18;
        CFDictionaryRef desc = DADiskCopyDescription(disk);
        CFURLRef path = desc ? CFDictionaryGetValue(desc, kDADiskDescriptionVolumePathKey) : NULL;
        char location[1024], source[64];
        snprintf(source, sizeof source, "/dev/%s", partition);
        struct statfs original;
        if (!path || !CFURLGetFileSystemRepresentation(path, true, (UInt8 *)location, sizeof location) ||
            statfs(location, &original) || strcmp(original.f_mntfromname, source) ||
            strcmp(original.f_fstypename, "ntfs") || !(original.f_flags & MNT_RDONLY)) return 18;
        CFRelease(desc);
        // Keep Apple's readable mount intact if the agent lacks device access
        // or the fixture is not exact. Repeat exclusively after release.
        DADiskRef originalParent = DADiskCopyWholeDisk(disk);
        const char *name = originalParent ? DADiskGetBSDName(originalParent) : NULL;
        char originalWhole[64], expectedSource[64];
        if (!name || snprintf(originalWhole, sizeof originalWhole, "/dev/%s", name) >= (int)sizeof originalWhole ||
            snprintf(expectedSource, sizeof expectedSource, "%ss1", originalWhole) >= (int)sizeof expectedSource ||
            strcmp(expectedSource, source) || !sameLabUser(&console) || !fixture(disk)) return 18;
        CFRelease(originalParent);
        int check = verifyBeforeRelease(originalWhole, source, disk, &console, verifyImage, releaseOriginal);
        if (check) return check;
        CFRelease(disk);
        sleep(2);
        disk = DADiskCreateFromBSDName(NULL, session, partition);
    }
    if (!disk || !fixture(disk) || identity(disk, false) != matched) return 5;
    DADiskRef parent = DADiskCopyWholeDisk(disk);
    if (!parent || !DADiskGetBSDName(parent)) return 6;
    char whole[64], dev[64], expected[64];
    snprintf(whole, sizeof whole, "/dev/%s", DADiskGetBSDName(parent));
    snprintf(dev, sizeof dev, "/dev/%s", partition);
    if (snprintf(expected, sizeof expected, "%ss1", whole) >= (int)sizeof expected || strcmp(expected, dev)) return 7;
    int result = verifyAfterRelease(whole, dev, verifyImage);
    // After release a failed exclusive check means the media is no longer
    // trusted. Do not select any driver for it, even for an automatic retry.
    if (result) return result;
    const char *point = ntfs ? "/Volumes/PorpoiseWindows" : "/Volumes/PorpoiseExt";
    const char *fs = ntfs ? "volisle" : "extbridge";
    const char *options = ntfs ? "volisle-rw,nodev,nosuid,noexec" : "nodev,nosuid,noexec";
    umask(022);
    struct stat created;
    if (!provider() || mkdir(point, 0755) || lstat(point, &created) ||
        !S_ISDIR(created.st_mode) || created.st_uid != 0 ||
        lchown(point, console.st_uid, console.st_gid)) return 9;
    fprintf(stderr, "Verified synthetic %s and provider\n", dev);
    DADiskRef ready = DADiskCreateFromBSDName(NULL, session, partition);
    if (!sameLabUser(&console) || !ready || !fixture(ready) || identity(ready, false) != matched) {
        removeMountDirectory(point, &created);
        return 10;
    }
    bool launched = invoke("/sbin/mount", (const char*[]){
        "/sbin/mount", "-F", "-k", "-t", fs, "-o", options, dev, point, NULL});
    struct statfs info;
    unsigned required = MNT_NODEV | MNT_NOSUID | MNT_NOEXEC | MNT_LOCAL;
    if (statfs(point, &info) || strcmp(info.f_mntfromname, dev) || strcmp(info.f_mntonname, point)) {
        fprintf(stderr, "No verified mount at the requested path. Inspect guest.\n");
        removeMountDirectory(point, &created);
        return 11;
    }
    bool confirmed = false;
    for (int n = 0; !confirmed && n < 50; ++n) {
        DADiskRef mounted = DADiskCreateFromBSDName(NULL, session, partition);
        if (!mounted) break;
        confirmed = identity(mounted, true) == matched;
        bool pending = !confirmed && identity(mounted, false) == matched;
        CFRelease(mounted);
        if (!pending) break;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    }
    if (!confirmed || statfs(point, &info) || strcmp(info.f_mntfromname, dev) ||
        strcmp(info.f_mntonname, point)) {
        fprintf(stderr, "Mount identity unconfirmed, inspect guest\n");
        return 12;
    }
    if (!ntfs) required |= MNT_JOURNALED;
    bool verified = launched && !strcmp(info.f_fstypename, fs) &&
        (info.f_flags & (required | MNT_DONTBROWSE | MNT_RDONLY)) == required;
    bool complete = false;
#ifdef PORPOISE_PACKAGE_TRIAL
    // The guest launch daemon leaves a verified mount available for other apps.
    // Finder owns normal ejection. Never hold a file open across that request.
    int approval = verified && sameLabUser(&console) ? publish(&info, console.st_uid) : -1;
    if (approval >= 0) {
        fprintf(stderr, "Local fixture ready for independent clients\n");
        while (!confirmedGone(point, dev)) sleep(1);
        unlink(approvalPath());
        close(approval);
        removeMountDirectory(point, &created);
        return 0;
    }
#else
    if (verified) {
        fprintf(stderr, "Protected USB mounted, waiting for clients\n");
        signal(SIGPIPE, SIG_IGN);
        printf("%s\n", partition);
        fflush(stdout);
        struct pollfd reply = {.fd = STDIN_FILENO, .events = POLLIN};
        char byte = 0;
        complete = poll(&reply, 1, 90000) > 0 && read(STDIN_FILENO, &byte, 1) == 1 && byte == 'Y';
    }
#endif
    if (!complete) fprintf(stderr, "No client pass, requesting normal unmount\n");
    sleep(3);
    DADiskRef current = DADiskCreateFromBSDName(NULL, session, partition);
    if (!current || identity(current, true) != matched || statfs(point, &info) ||
        strcmp(info.f_mntfromname, dev) || strcmp(info.f_mntonname, point)) {
        fprintf(stderr, "Mount changed, inspect guest without detaching\n");
        return 12;
    }
    DADiskUnmount(current, kDADiskUnmountOptionDefault, done, NULL);
    if (!waitForReply()) {
        fprintf(stderr, "Unmount unconfirmed, leave attached\n");
        return 13;
    }
    DADiskRef final = DADiskCreateFromBSDName(NULL, session, partition);
    if (!final || identity(final, false) != matched) return 14;
    DADiskRef ejectable = DADiskCopyWholeDisk(final);
    if (!ejectable || !geometry(ejectable, true, false)) return 14;
    DADiskEject(ejectable, kDADiskEjectOptionDefault, done, NULL);
    if (!waitForReply()) return 15;
    removeMountDirectory(point, &created);
    fprintf(stderr, "Guest USB eject completed\n");
    return complete ? 0 : 17;
}
