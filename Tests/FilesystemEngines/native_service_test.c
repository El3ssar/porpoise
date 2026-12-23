// Exercise decisions only. No live registration, device or service operations.
#define main unused_service_main
#include "../../scripts/filesystems/native/service.c"
#undef main
#include <assert.h>

int main(void) {
    struct media m = {1,2,1048576,67108864,71303168,"/dev/disk17s1","/dev/disk17"};
    slots[0] = (struct arrival){m.id,501,10};
    assert(!take(m.parent).expires);
    assert(take(m.id).expires == 10);
    assert(!take(m.id).expires);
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
    puts("Native service decisions passed");
}
