// Exercise decisions only. No live registration, device or service operations.
#define main unused_service_main
#include "../../scripts/filesystems/native/service.c"
#undef main
#include <assert.h>

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1],"--test-status")) {
        assert(writeAccess(STDOUT_FILENO,getuid(),accessResult(false,true)));
        assert(writeAccess(STDOUT_FILENO,getuid(),accessResult(false,false)));
        assert(writeAccess(STDOUT_FILENO,getuid(),accessResult(true,false)));
        return 0;
    }
    assert(argc == 1);
    assert(permissionError(EPERM) && permissionError(EACCES));
    assert(!permissionError(EBUSY) && !permissionError(EIO) && !permissionError(ENXIO));
    assert(!strcmp(accessResult(true,false),"verified"));
    assert(!strcmp(accessResult(false,false),"unconfirmed"));
    assert(!strcmp(accessResult(false,true),"denied"));
    assert(!strcmp(accessResult(true,true),"denied"));
    ntfs = true;
    assert(!strcmp(accessPath(),"/private/var/run/app.porpoise.native.drives.ntfs.access"));
    ntfs = false;
    assert(!strcmp(accessPath(),"/private/var/run/app.porpoise.native.drives.ext4.access"));
    struct media m = {1,2,1048576,67108864,71303168,"/dev/disk17s1","/dev/disk17"};
    slots[0] = (struct arrival){m.id,501,10};
    assert(!take(m.parent).expires);
    assert(take(m.id).expires == 10);
    assert(!take(m.id).expires);
    // Appearance can precede approval. Neither duplicate appearances nor
    // callbacks following a completed mount can renew the one-shot window.
    slots[0] = (struct arrival){m.id,501,2*NSEC_PER_SEC};
    noteAppearance(m.id,100,false);
    noteAppearance(m.id,200,false);
    assert(take(m.id).expires == 100+250*NSEC_PER_MSEC);
    noteAppearance(m.id,300,false);
    assert(!take(m.id).expires);
    slots[0] = (struct arrival){m.id,501,2*NSEC_PER_SEC};
    noteAppearance(m.id,100,true);
    assert(!take(m.id).expires);
    slots[0] = (struct arrival){m.id,501,50};
    noteAppearance(m.id,100,false);
    assert(take(m.id).expires == 50);
    struct ticket *first = reserve(m.id,m.parent), *second = reserve(m.id+2,m.parent);
    assert(first && second && !reserve(m.id,m.parent) && !reserve(0,m.parent));
    cancelPending(m.id);
    assert(!consume(first));
    assert(consume(second) && !consume(second));
    finishTicket(first);
    finishTicket(second);
    first = reserve(m.id,m.parent);
    atomic_store(&first->releasing,true);
    interruptRequest(m.id,true);
    assert(atomic_load(&first->pending) && !atomic_load(&first->releasing));
    cancelPending(m.parent);
    assert(atomic_load(&first->cancelled));
    assert(first && !consume(first));
    finishTicket(first);
    first = reserve(m.id,m.parent);
    atomic_store(&first->releasing,true);
    interruptRequest(m.id,true);
    interruptRequest(m.id,true);
    assert(!consume(first));
    finishTicket(first);
    assert(valid(m));
    assert(same(m,m));
    struct media other = m;
    other.id++;
    assert(!same(m,other));
    other = m;
    other.parent++;
    assert(!same(m,other));
    other = m;
    other.offset += 512;
    assert(!same(m,other));
    other.offset = INT64_MAX-511;
    assert(!valid(other));
    other = m;
    other.size = other.capacity;
    assert(!valid(other));
    other = m;
    strcpy(other.dev,"/dev/disk17s2");
    assert(valid(other) && !same(m,other));
    strcpy(other.dev,"/dev/disk1s2");
    assert(!valid(other));
    strcpy(other.dev,"/dev/disk17s2s3");
    assert(!valid(other));
    assert(!content(CFSTR("Apple_APFS"),false,true));
    assert(!content(CFSTR("Linux"),false,true));
    assert(content(CFSTR("Linux"),false,false));
    assert(content(CFSTR("Windows_NTFS"),false,true));
    struct statfs fs = {0};
    strcpy(fs.f_mntfromname,m.dev);
    strcpy(fs.f_mntonname,"/Volumes/test");
    strcpy(fs.f_fstypename,"volisle");
    fs.f_flags = MNT_NODEV|MNT_NOSUID|MNT_NOEXEC|MNT_LOCAL;
    assert(verified(&fs,m.dev,"/Volumes/test",true));
    assert(!verified(&fs,m.dev,"/Volumes/test",false));
    assert(!verified(&fs,m.dev,"/Volumes/elsewhere",true));
    assert(!verified(&fs,"/dev/disk17s2","/Volumes/test",true));
    strcpy(fs.f_fstypename,"extbridge");
    assert(!verified(&fs,m.dev,"/Volumes/test",false));
    fs.f_flags |= MNT_JOURNALED;
    assert(verified(&fs,m.dev,"/Volumes/test",false));
    unsigned changes[] = { MNT_RDONLY,MNT_DONTBROWSE,MNT_NODEV,MNT_NOSUID,MNT_NOEXEC,MNT_LOCAL };
    for (unsigned i=0;i<sizeof changes/sizeof changes[0];i++) {
        fs.f_flags ^= changes[i];
        assert(!verified(&fs,m.dev,"/Volumes/test",false));
        fs.f_flags ^= changes[i];
    }
    strcpy(fs.f_fstypename,"ntfs");
    fs.f_flags = MNT_RDONLY|MNT_LOCAL|MNT_NODEV|MNT_NOSUID|MNT_NOEXEC;
    assert(appleFallback(&fs,m.dev));
    assert(!appleFallback(&fs,"/dev/disk17s2"));
    for (unsigned i=0;i<sizeof changes/sizeof changes[0];i++) {
        if (changes[i] == MNT_DONTBROWSE) continue;
        fs.f_flags ^= changes[i];
        assert(!appleFallback(&fs,m.dev));
        fs.f_flags ^= changes[i];
    }
    strcpy(fs.f_fstypename,"volisle");
    assert(!appleFallback(&fs,m.dev));
    puts("Native service decisions passed");
}
