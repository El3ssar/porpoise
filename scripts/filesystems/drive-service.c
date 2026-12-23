// Admission only. No driver starts in production until independent qualification.
#include <DiskArbitration/DiskArbitration.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <IOKit/IOBSD.h>
#include <sys/mount.h>
#include <sys/disk.h>
#include <sys/ioctl.h>
#include "ext4-policy.h"
#include "ext4-preference.h"
#include <sys/stat.h>
#include <sys/wait.h>
#include <fcntl.h>
#include <errno.h>
#include <grp.h>
#include <unistd.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <os/log.h>

enum format { UNKNOWN, NTFS, EXT4 };

// Signature routing is not a health or access decision.
static enum format identify(int fd) {
    unsigned char h[4096];
    if (pread(fd, h, sizeof h, 0) != sizeof h) return UNKNOWN;
    bool ntfs = !memcmp(h + 3, "NTFS    ", 8) && h[510] == 0x55 && h[511] == 0xaa;
    bool ext = h[1080] == 0x53 && h[1081] == 0xef;
    if (ntfs == ext) return UNKNOWN;
    if (ntfs) return NTFS;
    // Extents, clean state, no journal recovery, external journal or orphan list.
    if ((h[1120] & 0x4c) != 0x40 || h[1082] != 1 || h[1083] ||
        memcmp(h+1256, "\0\0\0\0", 4) || memcmp(h+1252, "\0\0\0\0", 4)) return UNKNOWN;
    return EXT4;
}

#if !defined(DRIVE_TEST) && !defined(DRIVE_EVENTS_TEST)
struct ext4_observation {
    uint64_t capacity;
    uint8_t superblock[1024];
};

static enum ext4_screen screen_ext4(int fd, struct ext4_observation *sample) {
    uint32_t size = 0;
    uint64_t count = 0;
    unsigned char header[4096];
    int flags = fcntl(fd, F_GETFL);
    if (flags == -1 || (flags & O_ACCMODE) != O_RDONLY ||
        ioctl(fd, DKIOCGETBLOCKSIZE, &size) || !size ||
        ioctl(fd, DKIOCGETBLOCKCOUNT, &count) || count > UINT64_MAX / size ||
        pread(fd, header, sizeof header, 0) != sizeof header) return EXT4_INVALID;
    enum ext4_screen result = ext4_screen_header(header, sizeof header, count * size);
    if (result == EXT4_READ_ONLY_CANDIDATE) {
        sample->capacity = count * size;
        memcpy(sample->superblock, header + 1024, sizeof sample->superblock);
    }
    return result;
}
#endif

static pid_t start(int fd, enum format fs, const char *point, uid_t uid, gid_t gid) {
#if defined(DRIVE_TEST) || defined(DRIVE_EVENTS_TEST)
    // Only the two historical lab binaries have main functions under these
    // defines. Even there the prototype must never take a device or run as root.
    struct stat input;
    if (!uid || !gid || fs == UNKNOWN || getuid() != uid || geteuid() != uid ||
        fstat(fd, &input) || !S_ISREG(input.st_mode) || input.st_uid != uid) return -1;
    if (mkdir(point, 0700)) return -1;
    pid_t pid = -1;
    if (!chown(point, uid, gid)) pid = fork();
    if (pid < 0) rmdir(point);
    if (pid) return pid;

    // No shell, disk names, user paths or inherited daemon connections.
    if (dup2(fd, STDIN_FILENO) < 0) _exit(125);
    for (int i = getdtablesize() - 1; i >= 3; --i) close(i);
#if defined(DRIVE_EVENTS_TEST) && defined(DRIVE_GUEST_TEST) && defined(DRIVE_GUEST_ARRIVAL)
    if (!lockGuestImage(fs == NTFS)) _exit(124);
#endif
    if (!geteuid() && (setgroups(1, &gid) || setgid(gid) || setuid(uid))) _exit(125);
    if (geteuid() != uid || getuid() != uid || getgid() != gid) _exit(125);
    char *env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_CTYPE=en_US.UTF-8", NULL};
    char *nt[] = {"ntfs-3g", "/dev/fd/0", (char *)point, "-o", "no_detach,no_def_opts,norecover", NULL};
    char *ext[] = {"fuse2fs", "/dev/fd/0", (char *)point, "-f", "-s", "-o", "fakeroot", NULL};
    if (fs == NTFS) execve("./ntfs-3g", nt, env);
    else execve("./fuse2fs", ext, env);
    _exit(126);
#else
    // No verified read-only engine without journal replay yet. Never fall
    // through to the old write-capable worker, including for NTFS.
    return -1;
#endif
}

static bool eligible(CFDictionaryRef desc) {
    if (!desc) return false;
    CFTypeRef transport = CFDictionaryGetValue(desc, kDADiskDescriptionDeviceProtocolKey);
    CFTypeRef kind = CFDictionaryGetValue(desc, kDADiskDescriptionVolumeKindKey);
    CFTypeRef content = CFDictionaryGetValue(desc, kDADiskDescriptionMediaContentKey);
    return transport && CFEqual(transport, CFSTR("USB")) &&
        CFDictionaryGetValue(desc, kDADiskDescriptionDeviceInternalKey) == kCFBooleanFalse &&
#if defined(DRIVE_TEST) || defined(DRIVE_EVENTS_TEST)
        CFDictionaryGetValue(desc, kDADiskDescriptionMediaWritableKey) == kCFBooleanTrue &&
#endif
        CFDictionaryGetValue(desc, kDADiskDescriptionMediaLeafKey) == kCFBooleanTrue &&
        !CFDictionaryGetValue(desc, kDADiskDescriptionVolumePathKey) &&
        (!kind || CFEqual(kind, CFSTR("ntfs")) || CFEqual(kind, CFSTR("ext4"))) &&
        content && (CFEqual(content, CFSTR("Microsoft Basic Data")) ||
                    CFEqual(content, CFSTR("Windows_NTFS")) || CFEqual(content, CFSTR("Linux")) ||
                    CFEqual(content, CFSTR("Linux Filesystem")) ||
                    CFEqual(content, CFSTR("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7")) ||
                    CFEqual(content, CFSTR("0FC63DAF-8483-4772-8E79-3D69D8477DE4")));
}

#ifndef DRIVE_TEST
struct drive {
    uint64_t id;
    pid_t pid;
    uid_t owner;
    char point[128];
    char name[33];
    unsigned misses;
};
static struct drive drives[64];

#ifndef DRIVE_EVENTS_TEST
static uint64_t identity(DADiskRef disk) {
    io_service_t media = DADiskCopyIOMedia(disk);
    uint64_t id = 0;
    if (media) {
        IORegistryEntryGetRegistryEntryID(media, &id);
        IOObjectRelease(media);
    }
    return id;
}

static bool sameMedia(const char *name, uint64_t id) {
    io_service_t media = IOServiceGetMatchingService(kIOMainPortDefault,
        IOBSDNameMatching(kIOMainPortDefault, 0, name));
    if (!media) return false;
    uint64_t current = 0;
    IORegistryEntryGetRegistryEntryID(media, &current);
    IOObjectRelease(media);
    return current == id;
}

static bool inUse(const char *path) {
    struct statfs *mounts;
    int count = getmntinfo(&mounts, MNT_NOWAIT);
    if (count <= 0) return true;
    for (int i = 0; i < count; ++i)
        if (!strcmp(mounts[i].f_mntfromname, path)) return true;
    return false;
}

#endif

#if !defined(DRIVE_EVENTS_TEST) || !defined(DRIVE_GUEST_TEST)
// Never unmount by volume label. Only act on a live worker's private NFS mount.
static void detach(struct drive *d) {
    struct statfs *mounts;
    int count = getmntinfo(&mounts, MNT_NOWAIT);
    for (int i = 0; i < count; ++i) {
        struct statfs *m = &mounts[i];
        if (m->f_owner == d->owner && !strcmp(m->f_mntonname, d->point) &&
            !strcmp(m->f_fstypename, "nfs") && strstr(m->f_mntfromname, "/darwinfuse.")) {
            unmount(d->point, MNT_NOBLOCK);
            return;
        }
    }
}
#endif

#ifndef DRIVE_EVENTS_TEST
static uid_t console(gid_t *gid) {
    uid_t uid = 0;
    CFStringRef user = SCDynamicStoreCopyConsoleUser(NULL, &uid, gid);
    if (!user) return 0;
    CFRelease(user);
    return uid;
}

#endif

// A second approval or appearance for the same medium must not reopen it,
// including after a Finder eject. A reused BSD name can be a different medium.
static struct drive *lookup(uint64_t id) {
    for (size_t i = 0; i < 64; ++i)
        if (drives[i].id == id) return &drives[i];
    return NULL;
}

static bool paused(const char *marker) {
    struct stat st;
    return lstat(marker, &st) == 0 || errno != ENOENT;
}

#ifndef DRIVE_EVENTS_TEST
struct ext4_observer {
    uid_t (*consoleUser)(gid_t *);
    bool (*same)(const char *, uint64_t);
};

static bool current(struct ext4_observer observer, const char *name, uint64_t id, uid_t uid, gid_t gid) {
    gid_t group = 0;
    return observer.consoleUser(&group) == uid && group == gid && observer.same(name, id);
}

// Re-evaluate the exact medium and owner on every appearance, including
// reconnects at a new BSD name. This decision describes a restriction only.
static enum ext4_preference ext4_arrival(int fd, const char *name, uint64_t id,
        uid_t uid, gid_t gid, const char *marker, const char *root, uid_t policyOwner,
        struct ext4_observer observer) {
    struct ext4_observation first, last;
    if (!id || uid < 501 || !gid || paused(marker) || !current(observer, name, id, uid, gid) ||
        screen_ext4(fd, &first) != EXT4_READ_ONLY_CANDIDATE) return POLICY_UNKNOWN;
    enum ext4_preference policy = ext4_preference_at(root, policyOwner, first.superblock + 104);
    if (policy == POLICY_UNKNOWN || screen_ext4(fd, &last) != EXT4_READ_ONLY_CANDIDATE ||
        first.capacity != last.capacity || memcmp(first.superblock, last.superblock, sizeof first.superblock) ||
        !current(observer, name, id, uid, gid) || paused(marker)) return POLICY_UNKNOWN;
    return policy;
}
#endif

static bool attachVolume(uint64_t id, const char *name, int fd, uid_t uid, gid_t gid,
                         const char *directory, const char *marker) {
    if (!id) return false;
    struct drive *existing = lookup(id);
    if (existing) return existing->pid > 0;
    struct drive *slot = lookup(0);
    if (!slot || paused(marker)) return false;
    enum format fs = identify(fd);
    if (fs == UNKNOWN) return false;
#ifndef DRIVE_EVENTS_TEST
    if (fs == EXT4) {
        enum ext4_preference policy = ext4_arrival(fd, name, id, uid, gid, marker,
                                                   EXT4_SETTINGS, 0, (struct ext4_observer){console, sameMedia});
        os_log_info(OS_LOG_DEFAULT, "ext4 restriction %{public}d; automatic mounting held", (int)policy);
        return false;
    }
#endif
    // Keep mount points distinct even if a replacement arrives before cleanup.
    int n = snprintf(slot->point, sizeof slot->point, "%s/Porpoise-%s-%s-%llx",
                     directory, fs == NTFS ? "NTFS" : "ext4", name, (unsigned long long)id);
    if (n < 0 || (size_t)n >= sizeof slot->point) return false;
    pid_t pid = start(fd, fs, slot->point, uid, gid);
    if (pid <= 0) return false;
    slot->pid = pid;
    slot->owner = uid;
    slot->id = id;
    strlcpy(slot->name, name, sizeof slot->name);
    return true;
}

static void update(struct drive *d, bool gone, uid_t user) {
    if (d->pid > 0) {
        int status;
        pid_t result = waitpid(d->pid, &status, WNOHANG);
        if (result == 0) {
#if defined(DRIVE_EVENTS_TEST) && defined(DRIVE_GUEST_TEST)
            // The disposable guest may only remove a registration after a
            // confirmed clean worker exit. No forced unmount or signal.
            return;
#else
            // Registry misses can be transient. Never force a busy mount
            // away or interrupt a worker that may still be flushing.
            if (gone || user != d->owner) detach(d);
            return;
#endif
        }
        if (result < 0 && errno != ECHILD) return;
        if (result != d->pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
            // Preserve the failed registration for recovery. A missed lookup
            // cannot prove that the underlying mount has gone away.
            d->pid = -2;
            os_log_error(OS_LOG_DEFAULT, "Porpoise drive worker exit unconfirmed or abnormal");
            return;
        }
        if (rmdir(d->point) && errno != ENOENT) {
            d->pid = -2;
            os_log_error(OS_LOG_DEFAULT, "Porpoise mount point cleanup incomplete");
            return;
        }
        d->pid = 0;
    }
    if (gone && !d->pid) *d = (struct drive){0};
}

#ifndef DRIVE_EVENTS_TEST
static const char *pauseMarker = "/private/var/db/app.porpoise.drives.paused";

static bool consider(DADiskRef disk) {
    uint64_t id = identity(disk);
    const char *name = DADiskGetBSDName(disk);
    if (!id || !name || strncmp(name, "disk", 4) || strlen(name) > 32 ||
        strspn(name+4, "0123456789s") != strlen(name+4)) return false;
    struct drive *existing = lookup(id);
    if (existing) return existing->pid > 0;
    if (paused(pauseMarker) || !lookup(0) || DADiskIsClaimed(disk)) return false;
    CFDictionaryRef desc = DADiskCopyDescription(disk);
    bool ok = eligible(desc);
    if (desc) CFRelease(desc);
    if (!ok) return false;
    gid_t gid = 0;
    uid_t uid = console(&gid);
    if (uid < 501 || !gid) return false;
    char path[64];
    snprintf(path, sizeof path, "/dev/%s", name);
    if (inUse(path) || !sameMedia(name, id)) return false;
    int fd = open(path, O_RDONLY | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return false;
    struct stat st;
    bool started = !fstat(fd, &st) && S_ISBLK(st.st_mode) && sameMedia(name, id) &&
        !inUse(path) && attachVolume(id, name, fd, uid, gid, "/Volumes", pauseMarker);
    close(fd);
    return started;
}

static void appeared(DADiskRef disk, void *ctx) { consider(disk); }
static DADissenterRef approve(DADiskRef disk, void *ctx) {
    return consider(disk) ? DADissenterCreate(NULL, kDAReturnBusy, CFSTR("Porpoise is using this drive")) : NULL;
}

static void reap(CFRunLoopTimerRef timer, void *ctx) {
    gid_t gid;
    uid_t user = console(&gid);
    for (size_t i = 0; i < 64; ++i) {
        struct drive *d = &drives[i];
        if (!d->id) continue;
        // A single missed registry lookup is not evidence of disconnection.
        if (sameMedia(d->name, d->id)) d->misses = 0;
        else if (d->misses < 3) ++d->misses;
        update(d, d->misses >= 3, user);
    }
}

int main(void) {
    if (getuid() || chdir("/Library/PrivilegedHelperTools/app.porpoise.drives")) return 1;
    DASessionRef session = DASessionCreate(NULL);
    if (!session) return 1;
    DARegisterDiskMountApprovalCallback(session, NULL, approve, NULL);
    DARegisterDiskAppearedCallback(session, NULL, appeared, NULL);
    DASessionScheduleWithRunLoop(session, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent()+1, 1, 0, 0, reap, NULL);
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, kCFRunLoopDefaultMode);
    CFRunLoopRun();
    return 1;
}
#endif
#endif
