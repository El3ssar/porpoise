// One launchd job per format. Only an OS mount event can start a transaction.
// No client socket, caller-supplied paths, repair commands or polling remounts.
#include <DiskArbitration/DiskArbitration.h>
#include <IOKit/IOKitLib.h>
#include <dispatch/dispatch.h>
#include <sys/mount.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <time.h>
#include <stdatomic.h>
#include <pthread.h>
#include <os/log.h>
#include <pwd.h>
#include <spawn.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#include <errno.h>
#include <string.h>
#include "../ext4-preference.h"

#define ROOT "/Library/PrivilegedHelperTools/app.porpoise.native.drives/"
#define PROVIDER_ROOT "/Applications/Porpoise Drivers/"
static bool ntfs;
static dispatch_queue_t worker;
static char uidEnv[64], gidEnv[64], userEnv[256];

struct media {
    uint64_t id, parent;
    int64_t offset, size, capacity;
    char dev[64], whole[64];
};

static bool number(CFTypeRef value, int64_t *out) {
    return value && CFGetTypeID(value) == CFNumberGetTypeID() &&
        CFNumberGetValue(value, kCFNumberSInt64Type, out) && *out > 0;
}

static bool content(CFTypeRef value, bool whole, bool windows) {
    if (!value) return false;
    if (whole) return CFEqual(value, CFSTR("FDisk_partition_scheme")) ||
                      CFEqual(value, CFSTR("GUID_partition_scheme"));
    if (windows) return CFEqual(value, CFSTR("Windows_NTFS")) ||
                        CFEqual(value, CFSTR("Microsoft Basic Data")) ||
                        CFEqual(value, CFSTR("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"));
    return CFEqual(value, CFSTR("Linux")) || CFEqual(value, CFSTR("Linux Filesystem")) ||
        CFEqual(value, CFSTR("0FC63DAF-8483-4772-8E79-3D69D8477DE4"));
}

static bool describe(DADiskRef disk, struct media *m, bool whole, bool mounted) {
    CFDictionaryRef d = DADiskCopyDescription(disk);
    if (!d) return false;
    CFTypeRef bus = CFDictionaryGetValue(d, kDADiskDescriptionDeviceProtocolKey);
    CFTypeRef kind = CFDictionaryGetValue(d, kDADiskDescriptionVolumeKindKey);
    bool ok = bus && CFEqual(bus, CFSTR("USB")) &&
        content(CFDictionaryGetValue(d,kDADiskDescriptionMediaContentKey), whole, ntfs) &&
        (whole || !kind || (ntfs ? CFEqual(kind, CFSTR("ntfs")) || CFEqual(kind, CFSTR("volisle"))
                                 : CFEqual(kind, CFSTR("extbridge")) || CFEqual(kind, CFSTR("ext4")))) &&
        CFDictionaryGetValue(d,kDADiskDescriptionMediaWholeKey) == (whole ? kCFBooleanTrue : kCFBooleanFalse) &&
        CFDictionaryGetValue(d,kDADiskDescriptionDeviceInternalKey) == kCFBooleanFalse &&
        CFDictionaryGetValue(d,kDADiskDescriptionMediaWritableKey) == kCFBooleanTrue &&
        !!CFDictionaryGetValue(d,kDADiskDescriptionVolumePathKey) == mounted &&
        number(CFDictionaryGetValue(d,kDADiskDescriptionMediaSizeKey), whole ? &m->capacity : &m->size);
    CFRelease(d);
    if (!ok) return false;
    io_service_t media = DADiskCopyIOMedia(disk);
    if (!media) return false;
    ok = IORegistryEntryGetRegistryEntryID(media, whole ? &m->parent : &m->id) == KERN_SUCCESS;
    if (!whole) {
        CFTypeRef base = IORegistryEntryCreateCFProperty(media, CFSTR("Base"), NULL, 0);
        ok = ok && number(base, &m->offset);
        if (base) CFRelease(base);
    }
    IOObjectRelease(media);
    return ok;
}

static bool valid(struct media m) {
    if (!m.id || !m.parent || m.id == m.parent || m.offset <= 0 || m.offset % 512 ||
        m.capacity <= m.offset || m.size < (1<<20) || m.size % 512 || m.size > m.capacity-m.offset ||
        strncmp(m.whole, "/dev/disk", 9) || !m.whole[9] ||
        strspn(m.whole+9,"0123456789") != strlen(m.whole+9)) return false;
    size_t n = strlen(m.whole);
    return !strncmp(m.dev,m.whole,n) && m.dev[n] == 's' && m.dev[n+1] >= '1' &&
        m.dev[n+1] <= '9' && strspn(m.dev+n+1,"0123456789") == strlen(m.dev+n+1);
}

static bool identify(DADiskRef disk, struct media *m, bool mounted) {
    if (!disk || !describe(disk,m,false,mounted)) return false;
    DADiskRef whole = DADiskCopyWholeDisk(disk);
    if (!whole) return false;
    const char *part = DADiskGetBSDName(disk), *parent = DADiskGetBSDName(whole);
    bool ok = part && parent && describe(whole,m,true,false) &&
        snprintf(m->dev,64,"/dev/%s",part) < 64 && snprintf(m->whole,64,"/dev/%s",parent) < 64 && valid(*m);
    CFRelease(whole);
    return ok;
}

static bool same(struct media a, struct media b) {
    return a.id == b.id && a.parent == b.parent && a.size == b.size && a.offset == b.offset &&
        a.capacity == b.capacity && !strcmp(a.dev,b.dev) && !strcmp(a.whole,b.whole);
}

static bool attached(DASessionRef session, struct media m, bool mounted, bool requireFree) {
    DADiskRef disk = DADiskCreateFromBSDName(NULL, session, m.dev+5);
    struct media now = {0};
    bool ok = identify(disk,&now,mounted) && same(m,now) && (!requireFree || !DADiskIsClaimed(disk));
    if (disk) CFRelease(disk);
    return ok;
}

static bool active(uid_t user) {
    struct stat console, marker;
    return lstat("/private/var/db/app.porpoise.drives.paused",&marker) && errno == ENOENT &&
        !stat("/dev/console",&console) && S_ISCHR(console.st_mode) && user >= 501 && console.st_uid == user;
}

static bool current(DASessionRef session, struct media m, bool mounted, uid_t user) {
    return active(user) && attached(session,m,mounted,true);
}

// Only the read-only parser has a deadline. Never interrupt a mount or eject.
static bool run(const char *path, const char *const arguments[], int input) {
    char *const env[] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin","LC_ALL=C",uidEnv,gidEnv,userEnv,NULL};
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions)) return false;
    pid_t pid;
    int error = input < 0 ? 0 : posix_spawn_file_actions_adddup2(&actions,input,0);
    if (!error) error = posix_spawn(&pid,path,&actions,NULL,(char *const *)arguments,env);
    posix_spawn_file_actions_destroy(&actions);
    if (error) return false;
    int status;
    for (unsigned i=0;;i++) {
        pid_t rc = waitpid(pid,&status,input < 0 ? 0 : WNOHANG);
        if (rc == pid) return WIFEXITED(status) && !WEXITSTATUS(status);
        if (rc < 0 && errno != EINTR) return false;
        if (input >= 0 && i == 300) {
            kill(pid,SIGKILL);
            while (waitpid(pid,&status,0)<0 && errno == EINTR) {}
            return false;
        }
        usleep(100000);
    }
}

static bool invoke(const char *path, const char *const arguments[]) {
    return run(path,arguments,-1);
}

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


// One writer per format on the serial worker queue. Setup only observes the
// existing mount attempt. Never store disk identifiers, names or paths.
#define ACCESS_PREFIX "/private/var/run/app.porpoise.native.drives."
static const char *accessPath(void) {
    return ntfs ? ACCESS_PREFIX "ntfs.access" : ACCESS_PREFIX "ext4.access";
}

static bool writeAccess(int fd, uid_t user, const char *status) {
    return dprintf(fd,"%d %u %llu %s\n",getpid(),user,
        (unsigned long long)clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW),status) > 0;
}

static void publishAccess(uid_t user, const char *status) {
    const char *path = accessPath();
    char tmp[] = ACCESS_PREFIX "access.XXXXXX";
    int fd = mkstemp(tmp);
    if (fd < 0) { unlink(path); return; }
    bool ok = writeAccess(fd,user,status) && !fchmod(fd,0644);
    if (close(fd) || !ok || rename(tmp,path)) {
        unlink(tmp);
        unlink(path);
    }
}

// Reset for every transaction. Only a denial from the actual device open
// is a permission failure. Busy, unsupported and unsafe media are different.
static bool accessDenied;
static bool permissionError(int code) { return code == EPERM || code == EACCES; }
static const char *accessResult(bool verifiedMount, bool denied) {
    return denied ? "denied" : verifiedMount ? "verified" : "unconfirmed";
}

static bool screen(struct media m, bool mounted) {
    int fd = open(mounted ? m.whole : m.dev,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|(mounted ? 0 : O_EXCL));
    if (fd < 0) {
        int code = errno;
        if (permissionError(code)) accessDenied = true;
        os_log_error(OS_LOG_DEFAULT,"Porpoise device read denied or busy (%d)",code);
        return false;
    }
    struct stat st;
    bool ok = !fstat(fd,&st) && S_ISBLK(st.st_mode);
    char offset[32], size[32];
    snprintf(offset,sizeof offset,"%lld",mounted ? m.offset : 0LL);
    snprintf(size,sizeof size,"%lld",m.size);
    if (ok && !ntfs) {
        uint8_t header[4096];
        ok = pread(fd,header,sizeof header,0) == sizeof header &&
            ext4_preference_at(EXT4_SETTINGS,0,header+1024+104) == POLICY_DEFAULT;
    }
    ok = ok && run(ROOT "screen",(const char*[]){"screen",ntfs?"ntfs":"ext4",offset,size,NULL},fd);
    return !close(fd) && ok;
}

static void completed(DADiskRef disk, DADissenterRef error, void *ctx) {
    (void)disk;
    int *result = ctx;
    *result = error ? -1 : 1;
}

// Disk Arbitration callbacks are serialized on the main run loop. A worker
// may consume its one-shot ticket only if no intervening mount, unmount or
// eject request has superseded it. The ticket stays allocated until it exits.
struct ticket {
    uint64_t id, parent;
    atomic_bool pending, releasing, cancelled;
};
static struct ticket pending[32];
static pthread_mutex_t ticketLock = PTHREAD_MUTEX_INITIALIZER;

static struct ticket *reserve(uint64_t id, uint64_t parent) {
    struct ticket *t = NULL;
    if (!id || !parent) return NULL;
    pthread_mutex_lock(&ticketLock);
    size_t empty = 32;
    for (size_t i=0;i<32;i++) {
        if (!pending[i].id) empty = i;
        else if (pending[i].id == id) { empty = 32; break; }
    }
    if (empty < 32) {
        t = &pending[empty];
        t->parent = parent;
        t->id = id;
        atomic_init(&t->pending,true);
        atomic_init(&t->releasing,false);
        atomic_init(&t->cancelled,false);
    }
    pthread_mutex_unlock(&ticketLock);
    return t;
}

static void interruptRequest(uint64_t id, bool unmounting) {
    if (!id) return;
    pthread_mutex_lock(&ticketLock);
    for (size_t i=0;i<32;i++) {
        struct ticket *t = &pending[i];
        if (t->id != id && t->parent != id) continue;
        // Only the first partition unmount during our own DA request is
        // expected. Eject, disappearance and new mount requests always win.
        if (unmounting && t->id == id && atomic_exchange(&t->releasing,false)) continue;
        atomic_store(&t->pending,false);
        atomic_store(&t->cancelled,true);
    }
    pthread_mutex_unlock(&ticketLock);
}

static void cancelPending(uint64_t id) { interruptRequest(id,false); }

static void finishTicket(struct ticket *ticket) {
    pthread_mutex_lock(&ticketLock);
    ticket->id = ticket->parent = 0;
    pthread_mutex_unlock(&ticketLock);
}

static bool consume(struct ticket *ticket) {
    return atomic_exchange(&ticket->pending,false);
}

// Do not displace any writable mount or interrupt an app holding a file.
static bool releaseApple(DASessionRef session, struct media m, uid_t user, struct ticket *ticket) {
    DADiskRef disk = DADiskCreateFromBSDName(NULL,session,m.dev+5);
    if (!disk) return false;
    CFDictionaryRef d = DADiskCopyDescription(disk);
    CFURLRef path = d ? CFDictionaryGetValue(d,kDADiskDescriptionVolumePathKey) : NULL;
    char point[1024];
    struct statfs fs;
    bool allowed = path && CFURLGetFileSystemRepresentation(path,true,(UInt8 *)point,sizeof point) &&
        !strncmp(point,"/Volumes/",9) && !statfs(point,&fs) && !strcmp(fs.f_mntfromname,m.dev) &&
        !strcmp(fs.f_fstypename,"ntfs") && (fs.f_flags & MNT_RDONLY) && screen(m,true) &&
        current(session,m,true,user);
    if (d) CFRelease(d);
    int result = 0;
    if (allowed && atomic_load(&ticket->pending)) {
        DASessionScheduleWithRunLoop(session,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
        atomic_store(&ticket->releasing,true);
        if (atomic_load(&ticket->pending)) {
            DADiskUnmount(disk,kDADiskUnmountOptionDefault,completed,&result);
            while (!result) CFRunLoopRunInMode(kCFRunLoopDefaultMode,1,true);
        }
        atomic_store(&ticket->releasing,false);
        DASessionUnscheduleFromRunLoop(session,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
    }
    CFRelease(disk);
    return result == 1;
}

static bool verified(struct statfs *fs, const char *dev, const char *point, bool windows) {
    unsigned required = MNT_NODEV | MNT_NOSUID | MNT_NOEXEC | MNT_LOCAL;
    if (!windows) required |= MNT_JOURNALED;
    return !strcmp(fs->f_mntfromname,dev) && !strcmp(fs->f_mntonname,point) &&
        !strcmp(fs->f_fstypename,windows?"volisle":"extbridge") &&
        (fs->f_flags & (required|MNT_DONTBROWSE|MNT_RDONLY)) == required;
}

// Query the console user's registration, not root's extension inventory.
// The setup binary is installed under the root-owned helper directory.
static bool enabled(uid_t user) {
    char uid[32], account[32];
    snprintf(uid,sizeof uid,"%u",user);
    snprintf(account,sizeof account,"#%u",user);
    return invoke("/bin/launchctl",(const char*[]){"launchctl","asuser",uid,
        "/usr/bin/sudo","-n","-u",account,"--",ROOT "registration",ntfs?"NTFS":"ext4",NULL});
}

static bool refused(const char *stage) {
    os_log_error(OS_LOG_DEFAULT,"Porpoise USB stopped at %{public}s",stage);
    return false;
}

static bool appleFallback(const struct statfs *fs, const char *dev) {
    unsigned required = MNT_RDONLY|MNT_LOCAL|MNT_NODEV|MNT_NOSUID|MNT_NOEXEC;
    return !strcmp(fs->f_mntfromname,dev) && !strcmp(fs->f_fstypename,"ntfs") &&
        !strncmp(fs->f_mntonname,"/Volumes/",9) && (fs->f_flags & required) == required;
}

// Only restore a read-only volume we released ourselves. Never recover a
// changed identity, a failed exclusive screen or an ambiguous live mount.
static void restore(DASessionRef session, struct media m, uid_t user, struct ticket *ticket) {
    if (!ntfs || !current(session,m,false,user) || atomic_load(&ticket->cancelled) || !screen(m,false)) return;
    DADiskRef disk = DADiskCreateFromBSDName(NULL,session,m.dev+5);
    if (!disk) return;
    int result = 0;
    if (current(session,m,false,user) && !atomic_load(&ticket->cancelled)) {
        DASessionScheduleWithRunLoop(session,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
        DADiskMountWithArguments(disk,NULL,kDADiskMountOptionDefault,completed,&result,
            (CFStringRef[]){CFSTR("rdonly"),CFSTR("nodev"),CFSTR("nosuid"),CFSTR("noexec"),NULL});
        while (!result) CFRunLoopRunInMode(kCFRunLoopDefaultMode,1,true);
        DASessionUnscheduleFromRunLoop(session,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
    }
    CFRelease(disk);
    bool restored = result == 1 && current(session,m,true,user);
    struct statfs *mounts = NULL;
    int count = restored ? getmntinfo_r_np(&mounts,MNT_NOWAIT) : 0;
    bool found = false;
    for (int i=0;i<count;i++)
        if (appleFallback(&mounts[i],m.dev)) found = true;
    free(mounts);
    if (!found) refused("Apple read-only fallback");
}

static bool mountDrive(DASessionRef session, struct media m, uid_t user, struct ticket *ticket) {
    struct passwd *account = getpwuid(user);
    if (!account || !account->pw_name || strlen(account->pw_name)>200 || !account->pw_gid) return false;
    snprintf(uidEnv,sizeof uidEnv,"SUDO_UID=%u",user);
    snprintf(gidEnv,sizeof gidEnv,"SUDO_GID=%u",account->pw_gid);
    snprintf(userEnv,sizeof userEnv,"SUDO_USER=%s",account->pw_name);
    if (!provider()) return refused("provider identity");
    if (!enabled(user)) return refused("registration");
    if (ntfs) {
        if (!current(session,m,true,user)) return refused("original identity");
        if (!releaseApple(session,m,user,ticket)) return refused("read-only preflight or busy volume");
        sleep(2);
    }
    if (!current(session,m,false,user) || !atomic_load(&ticket->pending)) return refused("detached identity or cancellation");
    if (!screen(m,false)) return refused("partition screen");
    if (!provider() || !enabled(user)) {
        restore(session,m,user,ticket);
        return refused("provider recheck");
    }
    char point[128];
    snprintf(point,sizeof point,"/Volumes/Porpoise-%s-XXXXXX",ntfs?"NTFS":"ext4");
    if (!mkdtemp(point)) { restore(session,m,user,ticket); return refused("mount directory"); }
    struct stat created;
    if (lstat(point,&created) || !S_ISDIR(created.st_mode) || created.st_uid != 0) return false;
    const char *fs = ntfs?"volisle":"extbridge";
    const char *opts = ntfs?"volisle-rw,nodev,nosuid,noexec":"nodev,nosuid,noexec";
    if (chmod(point,0755) || !current(session,m,false,user) || !consume(ticket)) {
        removeMountDirectory(point,&created);
        restore(session,m,user,ticket);
        return refused("mount directory or identity");
    }
    bool launched = invoke("/sbin/mount",(const char*[]){
        "/sbin/mount","-F","-k","-t",fs,"-o",opts,m.dev,point,NULL});
    struct statfs info;
    for (int i=0;launched && i<50;i++) {
        if (!statfs(point,&info) && verified(&info,m.dev,point,ntfs) &&
            current(session,m,true,user)) return true;
        usleep(100000);
    }
    // Never force an eject or act on a different/reused mount.
    if (!statfs(point,&info) && !strcmp(info.f_mntfromname,m.dev) &&
        !strcmp(info.f_mntonname,point) && attached(session,m,true,false))
        (void)unmount(point,0);
    if (statfs(point,&info) || !strcmp(info.f_mntonname,point))
        return refused("ejection unconfirmed");
    restore(session,m,user,ticket);
    removeMountDirectory(point,&created);
    return false;
}

// A peek can admit one mount request. The public approval callback does
// not identify the requester or carry its requested mount options.
struct arrival { uint64_t id; uid_t user; uint64_t expires; };
static struct arrival slots[32];

static struct arrival take(uint64_t id) {
    for (size_t i=0;i<32;i++) {
        if (slots[i].id == id) {
            struct arrival entry = slots[i];
            slots[i].expires = 0;
            return entry;
        }
    }
    return (struct arrival){0};
}

// Disk Arbitration can announce an unmounted disk just before asking for
// approval. Allow only the first matching request in that short event burst.
// Use continuous time so sleep or clock corrections cannot extend admission.
static uint64_t nowNS(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }

static void noteAppearance(uint64_t id, uint64_t now, bool mounted) {
    for (size_t i=0;i<32;i++) {
        if (slots[i].id != id) continue;
        uint64_t end = mounted ? 0 : now + 250*NSEC_PER_MSEC;
        if (slots[i].expires > end) slots[i].expires = end;
    }
}

static uint64_t mediaID(DADiskRef disk) {
    io_service_t media = DADiskCopyIOMedia(disk);
    if (!media) return 0;
    uint64_t id = 0;
    if (IORegistryEntryGetRegistryEntryID(media,&id) != KERN_SUCCESS) id = 0;
    IOObjectRelease(media);
    return id;
}

static void appeared(DADiskRef disk, void *ctx) {
    (void)ctx;
    CFDictionaryRef d = DADiskCopyDescription(disk);
    noteAppearance(mediaID(disk),nowNS(),!d || CFDictionaryContainsKey(d,kDADiskDescriptionVolumePathKey));
    if (d) CFRelease(d);
}

static void peek(DADiskRef disk, void *ctx) {
    (void)ctx;
    struct media m = {0};
    struct stat console;
    if (!identify(disk,&m,false) || stat("/dev/console",&console) || !active(console.st_uid)) return;
    uint64_t now = nowNS();
    size_t slot = 32;
    for (size_t i=0;i<32;i++) {
        if (slots[i].id == m.id) return;
        if (slots[i].expires < now) slot = i;
    }
    os_log(OS_LOG_DEFAULT,"Porpoise USB arrival");
    if (slot != 32) slots[slot] = (struct arrival){m.id,console.st_uid,now+2*NSEC_PER_SEC};
}

static DADissenterRef intervening(DADiskRef disk, void *ctx) {
    uint64_t id = mediaID(disk);
    (void)take(id);
    interruptRequest(id,ctx != NULL);
    return NULL;
}

static void disappeared(DADiskRef disk, void *ctx) {
    (void)intervening(disk,ctx);
}

static DADissenterRef approval(DADiskRef disk, void *ctx) {
    (void)ctx;
    struct media m = {0};
    cancelPending(mediaID(disk));
    if (!identify(disk,&m,false)) {
        (void)take(mediaID(disk));
        return NULL;
    }
    struct arrival entry = take(m.id);
    if (DADiskIsClaimed(disk)) { refused("claimed at approval"); return NULL; }
    if (entry.expires <= nowNS() || !active(entry.user)) {
        refused("no fresh arrival");
        return NULL;
    }
    os_log(OS_LOG_DEFAULT,"Porpoise mount admission");
    DADissenterRef hold = ntfs ? NULL : DADissenterCreate(NULL,kDAReturnBusy,CFSTR("Porpoise drive check"));
    if (!ntfs && !hold) return NULL;
    struct ticket *ticket = reserve(m.id,m.parent);
    if (!ticket) return hold;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),worker,^{
        DASessionRef session = DASessionCreate(NULL);
        accessDenied = false;
        publishAccess(entry.user,"checking");
        bool ok = session && atomic_load(&ticket->pending) && mountDrive(session,m,entry.user,ticket);
        publishAccess(entry.user,accessResult(ok,accessDenied));
        finishTicket(ticket);
        if (session) CFRelease(session);
        os_log(OS_LOG_DEFAULT,"Porpoise %{public}s USB mount %{public}s",ntfs?"NTFS":"ext4",
               ok?"verified":"unconfirmed or refused");
    });
    return hold;
}

int main(int argc, char **argv) {
    if (argc != 2 || getuid() || geteuid() || chdir("/")) return 1;
    ntfs = !strcmp(argv[1],"ntfs");
    if (!ntfs && strcmp(argv[1],"ext4")) return 1;
    umask(022);
    unlink(accessPath());
    DASessionRef session = DASessionCreate(NULL);
    if (!session) return 2;
    worker = dispatch_queue_create("app.porpoise.native.worker",DISPATCH_QUEUE_SERIAL);
    DARegisterDiskPeekCallback(session,NULL,0,peek,NULL);
    DARegisterDiskAppearedCallback(session,NULL,appeared,NULL);
    DARegisterDiskDisappearedCallback(session,NULL,disappeared,NULL);
    // Keep the approval session independent of discovery callbacks.
    DASessionRef gate = DASessionCreate(NULL);
    if (!gate) return 2;
    DARegisterDiskMountApprovalCallback(gate,NULL,approval,NULL);
    DARegisterDiskUnmountApprovalCallback(gate,NULL,intervening,&ntfs);
    DARegisterDiskEjectApprovalCallback(gate,NULL,intervening,NULL);
    DASessionScheduleWithRunLoop(gate,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
    DASessionScheduleWithRunLoop(session,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
    CFRunLoopRun();
    return 3;
}
