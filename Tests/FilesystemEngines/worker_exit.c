// Offline only. Exercise the service with short-lived child processes and
// empty fixture directories. Never open a device, mount, signal or eject.
#define DRIVE_EVENTS_TEST
#define DRIVE_GUEST_TEST
#include "../../scripts/filesystems/drive-service.c"
#include <assert.h>
#include <stdlib.h>

static void check_exit(int code, bool already_reaped, bool occupied) {
    struct drive *d = lookup(0);
    assert(d);
    d->id = 7;
    strcpy(d->point, "/private/tmp/porpoise-exit-XXXXXXXX");
    assert(mkdtemp(d->point));
    char nested[160];
    snprintf(nested, sizeof nested, "%s/occupied", d->point);
    if (occupied) assert(!mkdir(nested, 0700));
    pid_t pid = fork();
    assert(pid >= 0);
    if (!pid) _exit(code);
    d->pid = pid;
    if (already_reaped) assert(waitpid(pid, NULL, 0) == pid);
    for (int i = 0; i < 1000 && d->pid > 0; ++i) {
        update(d, false, getuid());
        usleep(1000);
    }
    bool failed = code || already_reaped || occupied;
    struct stat status;
    if (!failed) assert(lstat(d->point, &status) < 0 && errno == ENOENT);
    assert(d->pid == (failed ? -2 : 0));
    update(d, true, getuid());
    if (failed) {
        if (occupied) assert(!rmdir(nested));
        assert(lookup(7) == d && d->pid == -2 && rmdir(d->point) == 0);
        *d = (struct drive){0};
    }
    assert(!lookup(7));
}

int main(void) {
    if (!getuid() || getuid() != geteuid()) return 1;
    check_exit(0, false, false);
    check_exit(0, false, true);
    check_exit(1, false, false);
    check_exit(0, true, false);
    puts("Clean, failed and unverifiable worker exits distinguished");
}
