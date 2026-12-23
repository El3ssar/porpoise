// One launchd job per format. Only an OS mount event can start a transaction.
// No client socket, caller-supplied paths, repair commands or polling remounts.
#include <DiskArbitration/DiskArbitration.h>
#include <IOKit/IOKitLib.h>
#include <dispatch/dispatch.h>
#include <sys/mount.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/syslog.h>
#include <pwd.h>
#include <spawn.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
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


static bool screen(struct media m, bool mounted) {
    int fd = open(mounted ? m.whole : m.dev,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|(mounted ? 0 : O_EXCL));
    if (fd < 0) return false;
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

// Do not displace any writable mount or interrupt an app holding a file.
static bool releaseApple(DASessionRef session, struct media m, uid_t user) {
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
    if (allowed) {
        DASessionScheduleWithRunLoop(session,CFRunLoopGetCurrent(),kCFRunLoopDefaultMode);
        DADiskUnmount(disk,kDADiskUnmountOptionDefault,completed,&result);
        while (!result) CFRunLoopRunInMode(kCFRunLoopDefaultMode,1,true);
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

static bool mountDrive(DASessionRef session, struct media m, uid_t user) {
    struct passwd *account = getpwuid(user);
    if (!account || !account->pw_name || strlen(account->pw_name)>200 || !account->pw_gid) return false;
    snprintf(uidEnv,sizeof uidEnv,"SUDO_UID=%u",user);
    snprintf(gidEnv,sizeof gidEnv,"SUDO_GID=%u",account->pw_gid);
    snprintf(userEnv,sizeof userEnv,"SUDO_USER=%s",account->pw_name);
    if (!provider() || !enabled(user)) return false;
    if (ntfs) {
        if (!current(session,m,true,user) || !releaseApple(session,m,user)) return false;
        sleep(2);
    }
    if (!current(session,m,false,user) || !screen(m,false) || !provider() || !enabled(user)) return false;
    char point[128];
    snprintf(point,sizeof point,"/Volumes/Porpoise-%s-XXXXXX",ntfs?"NTFS":"ext4");
    if (!mkdtemp(point)) return false;
    struct stat created;
    if (lstat(point,&created) || !S_ISDIR(created.st_mode) || created.st_uid != 0) return false;
    const char *fs = ntfs?"volisle":"extbridge";
    const char *opts = ntfs?"volisle-rw,nodev,nosuid,noexec":"nodev,nosuid,noexec";
    if (chmod(point,0755) || !current(session,m,false,user)) {
        removeMountDirectory(point,&created);
        return false;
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
        syslog(LOG_ERR,"Ejection unconfirmed. Keep the drive connected and check Finder.");
    removeMountDirectory(point,&created);
    return false;
}

// A peek precedes the initial automatic mount. Consume it once, so an
// explicit read-only mount later in the attachment never becomes a write.
struct arrival { uint64_t id; uid_t user; CFAbsoluteTime expires; };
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

// End the admission window as soon as the disk appears, including when
// automount was skipped. Later manual requests do not carry a fresh peek.
static void appeared(DADiskRef disk, void *ctx) {
    (void)ctx;
    io_service_t media = DADiskCopyIOMedia(disk);
    if (!media) return;
    uint64_t id;
    if (IORegistryEntryGetRegistryEntryID(media,&id) == KERN_SUCCESS) (void)take(id);
    IOObjectRelease(media);
}

static void peek(DADiskRef disk, void *ctx) {
    (void)ctx;
    struct media m = {0};
    struct stat console;
    if (!identify(disk,&m,false) || stat("/dev/console",&console) || !active(console.st_uid)) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    size_t slot = 32;
    for (size_t i=0;i<32;i++) {
        if (slots[i].id == m.id) return;
        if (slots[i].expires < now) slot = i;
    }
    if (slot != 32) slots[slot] = (struct arrival){m.id,console.st_uid,now+15};
}

static DADissenterRef approval(DADiskRef disk, void *ctx) {
    (void)ctx;
    struct media m = {0};
    if (!identify(disk,&m,false)) return NULL;
    struct arrival entry = take(m.id);
    if (DADiskIsClaimed(disk)) return NULL;
    if (entry.expires <= CFAbsoluteTimeGetCurrent() || !active(entry.user)) return NULL;
    DADissenterRef hold = ntfs ? NULL : DADissenterCreate(NULL,kDAReturnBusy,CFSTR("Porpoise drive check"));
    if (!ntfs && !hold) return NULL;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),worker,^{
        DASessionRef session = DASessionCreate(NULL);
        bool ok = session && mountDrive(session,m,entry.user);
        if (session) CFRelease(session);
        syslog(ok ? LOG_INFO : LOG_WARNING,"%s USB mount %s",ntfs?"NTFS":"ext4",
               ok?"verified":"unconfirmed or refused");
    });
    return hold;
}

int main(int argc, char **argv) {
    if (argc != 2 || getuid() || geteuid() || chdir("/")) return 1;
    ntfs = !strcmp(argv[1],"ntfs");
    if (!ntfs && strcmp(argv[1],"ext4")) return 1;
    umask(022);
    DASessionRef session = DASessionCreate(NULL);
    if (!session) return 2;
    worker = dispatch_queue_create("app.porpoise.native.worker",DISPATCH_QUEUE_SERIAL);
    DARegisterDiskPeekCallback(session,NULL,0,peek,NULL);
    DARegisterDiskAppearedCallback(session,NULL,appeared,NULL);
    DARegisterDiskMountApprovalCallback(session,NULL,approval,NULL);
    DASessionSetDispatchQueue(session,dispatch_get_main_queue());
    dispatch_main();
}
