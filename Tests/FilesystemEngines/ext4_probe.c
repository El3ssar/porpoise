// Exercise production screening and handoff with an in-memory pseudo-descriptor.
// Never enter main, open a device, mount anything, or send messages to the system.
#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/disk.h>
#include <unistd.h>
#include <os/log.h>
#include <assert.h>
#include <string.h>

static int access_mode;
static const unsigned char *fixture, *replacement;
static size_t available;
static uint64_t sectors;
static unsigned reads;
static bool closed;
static const int descriptor = 15327;
static int fixture_flags(int fd, int command) {
    assert(fd == descriptor && command == F_GETFL);
    return access_mode;
}
static ssize_t fixture_read(int fd, void *out, size_t count, off_t offset) {
    assert(!closed && fd == descriptor && !offset && count == 4096);
    reads++;
    size_t length = available < count ? available : count;
    memcpy(out, reads == 2 && replacement ? replacement : fixture, length);
    return length;
}
static int fixture_disk(int fd, unsigned long op, void *value) {
    assert(fd == descriptor);
    if (op == DKIOCGETBLOCKSIZE) *(uint32_t *)value = 512;
    else {
        assert(op == DKIOCGETBLOCKCOUNT);
        *(uint64_t *)value = sectors;
    }
    return 0;
}
// Inject only at the OS boundary. The admission and policy functions below
// are compiled without either of the historical worker-enabling test defines.
#include <DiskArbitration/DiskArbitration.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <IOKit/IOBSD.h>
#include <sys/mount.h>
#include "../../scripts/filesystems/ext4-preference.h"

enum routeFault { CLEAR, CLAIMED, BUSY, NO_TABLE, OPEN_BUSY, BAD_STAT, REGULAR, REUSED, LATE_BUSY, LATE_NO_TABLE };
static enum routeFault routeFault;
static int opens, closes, tables, identities, observations;
static const char *emptyPolicy;
static CFDictionaryRef description(void) {
    const void *keys[] = {kDADiskDescriptionDeviceProtocolKey, kDADiskDescriptionDeviceInternalKey,
                          kDADiskDescriptionMediaLeafKey, kDADiskDescriptionMediaContentKey};
    const void *values[] = {CFSTR("USB"), kCFBooleanFalse, kCFBooleanTrue, CFSTR("Linux")};
    return CFDictionaryCreate(NULL, keys, values, 4, &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
}
static CFStringRef fakeUser(uid_t *user, gid_t *group) {
    *user = 501;
    *group = 20;
    return CFRetain(CFSTR("fixture"));
}
static int fakeTable(struct statfs **table) {
    static struct statfs record;
    *table = &record;
    ++tables;
    if (routeFault == NO_TABLE || (tables == 2 && routeFault == LATE_NO_TABLE)) return 0;
    bool busy = routeFault == BUSY || (tables == 2 && routeFault == LATE_BUSY);
    strlcpy(record.f_mntfromname, busy ? "/dev/disk99s1" : "/dev/other", sizeof record.f_mntfromname);
    return 1;
}
static int fakeOpen(const char *path, int flags) {
    assert(!strcmp(path, "/dev/disk99s1") && !opens && tables == 1);
    assert(flags == (O_RDONLY | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK));
    opens++;
    if (routeFault == OPEN_BUSY) { errno = EBUSY; return -1; }
    return descriptor;
}
static int fakeStat(int fd, struct stat *info) {
    assert(fd == descriptor && opens && !closes);
    info->st_mode = routeFault == REGULAR ? S_IFREG : S_IFBLK;
    return routeFault == BAD_STAT ? -1 : 0;
}
static int fakeClose(int fd) {
    assert(fd == descriptor && opens && !closes);
    closed = true;
    closes++;
    return 0;
}
#undef EXT4_SETTINGS
#define EXT4_SETTINGS emptyPolicy
#define DADiskCopyIOMedia(disk) 1
#define IOServiceGetMatchingService(port, match) 1
#define IORegistryEntryGetRegistryEntryID(media, out) (*(out) = (++identities == 3 && routeFault == REUSED ? 42 : 41))
#define IOObjectRelease(media) ((void)(media))
#define DADiskGetBSDName(disk) "disk99s1"
#define DADiskIsClaimed(disk) (routeFault == CLAIMED)
#define DADiskCopyDescription(disk) description()
#define SCDynamicStoreCopyConsoleUser(store, user, group) fakeUser(user, group)
#define getmntinfo(table, flags) fakeTable(table)
#define unmount(point, flags) assert(0 && "unexpected unmount")
#define open fakeOpen
#define close fakeClose
#define fstat fakeStat
#define main unused_service_entry
#define fcntl fixture_flags
#define pread fixture_read
#define ioctl fixture_disk
#undef os_log_info
#define os_log_info(log, format, result) do { assert((result) == POLICY_DEFAULT); observations++; } while (0)
#include "../../scripts/filesystems/drive-service.c"

int inspect_fixture(const unsigned char *bytes, size_t length, uint64_t blocks, int mode) {
    fixture = bytes;
    available = length;
    sectors = blocks;
    access_mode = mode;
    reads = 0;
    struct ext4_observation sample;
    replacement = NULL;
    int result = screen_ext4(descriptor, &sample);
    assert(reads <= 1);
    if (mode != O_RDONLY) assert(!reads);
    return result;
}
int identify_fixture(void) { return identify(descriptor); }
int production_worker(int format) {
    // Refuse the historical worker at compile time as well as at runtime.
    return start(descriptor, format, NULL, 501, 20);
}

static int fault, checks;
static uid_t fakeConsole(gid_t *group) {
    checks++;
    *group = checks == 2 && fault == 2 ? 80 : 20;
    return checks == 2 && fault == 1 ? 502 : 501;
}
static bool fakeSame(const char *name, uint64_t id) {
    return name && id && !(checks == 2 && fault == 3);
}
int arrival(const char *root, const char *pause, const unsigned char *first, const unsigned char *last,
            const char *name, uint64_t identifier, int problem) {
    access_mode = O_RDONLY;
    fixture = first;
    replacement = last;
    sectors = 262144;
    available = 4096;
    reads = checks = 0;
    fault = problem;
    enum ext4_preference result = ext4_arrival(descriptor, name, identifier, 501, 20, pause, root,
        getuid(), (struct ext4_observer){fakeConsole, fakeSame});
    replacement = NULL;
    if (result != POLICY_UNKNOWN) assert(reads == 2 && checks == 2);
    assert(start(descriptor, EXT4, NULL, 501, 20) == -1);
    assert(!lookup(identifier) || !identifier);
    return result;
}

int admission(const char *absent, const unsigned char *header) {
    const char *saved = pauseMarker;
    emptyPolicy = pauseMarker = absent;
    fixture = header;
    replacement = NULL;
    available = 4096;
    sectors = 262144;
    access_mode = O_RDONLY;
    for (routeFault = CLEAR; routeFault <= LATE_NO_TABLE; routeFault++) {
        closed = false;
        reads = opens = closes = tables = identities = observations = 0;
        assert(!consider((DADiskRef)(uintptr_t)1));
        assert(opens == (routeFault == CLEAR || routeFault >= OPEN_BUSY));
        assert(closes == (opens && routeFault != OPEN_BUSY));
        assert(observations == (routeFault == CLEAR));
        assert(reads == (routeFault == CLEAR ? 3 : 0));
        // Even entering worker dispatch would populate the mount point buffer.
        assert(!lookup(41) && !drives[0].point[0] && !drives[0].pid);
    }
    closed = false;
    pauseMarker = saved;
    emptyPolicy = NULL;
    return LATE_NO_TABLE + 1;
}
