#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include "ntfs-diagnose.h"
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* Finite offline format. All byte counts and offsets are checked before use.
 * At most six positional reads, the largest being the 32-record MFT. */
enum { SECTOR = 512, RECORD = 1024, PAGE = 4096, MFT_SIZE = 32 * RECORD };
typedef uint8_t byte;

static uint16_t u16(const byte *p) {
    return p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t u32(const byte *p) {
    return u16(p) | ((uint32_t)u16(p + 2) << 16);
}

static uint64_t u64(const byte *p) {
    return u32(p) | ((uint64_t)u32(p + 4) << 32);
}

struct source {
    int fd;
    uint64_t size;
};

static bool read_at(struct source src, uint64_t pos, byte *out, size_t count) {
    return pos <= src.size && count <= src.size - pos &&
           pread(src.fd, out, count, (off_t)pos) == (ssize_t)count;
}

static bool boot_valid(const byte *b, uint64_t size) {
    return !memcmp(b + 3, "NTFS    ", 8) && u16(b + 11) == SECTOR &&
           b[13] == 8 && !u16(b + 14) && !b[16] && !u16(b + 17) &&
           !u16(b + 19) && !u16(b + 22) && !u32(b + 32) &&
           u64(b + 40) == size / SECTOR - 1 && b[64] == 246 &&
           b[68] == 1 && u64(b + 72) && u16(b + 510) == 0xaa55;
}

/* All supported runs occupy whole clusters between the two boot sectors.
 * Bound the LCN before multiplying, including for the initial bootstrap. */
static bool fits(struct source src, uint64_t lcn, uint64_t count) {
    uint64_t limit = (src.size - SECTOR) / PAGE;
    return lcn && lcn < limit && count && count <= limit - lcn;
}

static bool fixup(byte *block, unsigned sectors, unsigned minimum, unsigned limit) {
    unsigned usa = u16(block + 4);
    if (usa < minimum || usa % 2 || u16(block + 6) != sectors + 1 ||
        usa + 2 * (sectors + 1) > limit || !u16(block + usa))
        return false;
    for (unsigned i = 1; i <= sectors; ++i) {
        byte *end = block + i * SECTOR - 2;
        if (u16(end) != u16(block + usa))
            return false;
        memcpy(end, block + usa + 2 * i, 2);
    }
    return true;
}

struct file {
    byte *record;
    unsigned cursor, used;
    uint16_t first_id;
    unsigned count;
};

static bool open_record(struct file *f, byte *mft, unsigned number) {
    byte *r = mft + number * RECORD;
    unsigned start = u16(r + 20), used = u32(r + 24);
    if (memcmp(r, "FILE", 4) || !u16(r + 16) || u16(r + 18) != 1 ||
        u16(r + 22) != (number == 5 ? 3 : 1) || u32(r + 44) != number ||
        u32(r + 28) != RECORD || u64(r + 32) || used > RECORD || used % 8 ||
        start % 8 || start + 4 > used || start > 510 ||
        !fixup(r, 2, 48, start))
        return false;
    *f = (struct file){.record = r, .cursor = start, .used = used};
    return true;
}

/* Consume exactly the attributes for this record. Lists, extra streams and
 * duplicate attributes cannot be skipped on the way to the terminator. */
static const byte *attribute(struct file *f, uint32_t tag, bool external) {
    const byte *a = f->record + f->cursor;
    unsigned remaining = f->used - f->cursor;
    if (remaining < 24 || u32(a) != tag || a[8] != external ||
        a[9] != (tag == 0x90 ? 4 : 0) || u16(a + 12) || f->count >= 2)
        return NULL;
    unsigned length = u32(a + 4), id = u16(a + 14);
    if (length < (external ? 64 : 24) || length % 8 || length > remaining ||
        id == u16(f->record + 40) || (f->count && id == f->first_id))
        return NULL;
    if (!f->count)
        f->first_id = id;
    ++f->count;
    f->cursor += length;
    return a;
}

static bool finished(const struct file *f) {
    unsigned left = f->used - f->cursor;
    return left >= 4 && left <= 8 && u32(f->record + f->cursor) == UINT32_MAX;
}

static const byte *resident(struct file *f, uint32_t tag, unsigned *size) {
    const byte *a = attribute(f, tag, false);
    if (!a)
        return NULL;
    unsigned length = u32(a + 4), pos = u16(a + 20);
    *size = u32(a + 16);
    if (u16(a + 22) || pos < 24 || pos % 8 || pos > length || *size > length - pos ||
        length - pos - *size >= 8)
        return NULL;
    if (tag == 0x90) {
        unsigned name = u16(a + 10);
        if (name < 24 || name + 8 > pos || memcmp(a + name, "$\0I\0" "3\0" "0\0", 8))
            return NULL;
    }
    return a + pos;
}

struct run {
    uint64_t start, end, logical;
};

static uint64_t field(const byte *p, unsigned width) {
    uint64_t result = 0;
    while (width)
        result = (result << 8) | p[--width];
    return result;
}

static bool stream(struct source src, struct file *f, struct run *run) {
    const byte *a = attribute(f, 0x80, true);
    if (!a || u64(a + 16) || u16(a + 34) || u32(a + 36))
        return false;
    unsigned length = u32(a + 4), pos = u16(a + 32);
    if (pos < 64 || pos % 8 || pos >= length)
        return false;
    const byte *mapping = a + pos;
    unsigned n = mapping[0] & 15, m = mapping[0] >> 4;
    unsigned bytes = n + m + 2;
    if (!n || n > 8 || !m || m > 8 || bytes > length - pos ||
        mapping - f->record + bytes > 510 || mapping[bytes - 1] ||
        (mapping[n + m] & 0x80) || (u32(f->record + 44) == 1 && m != 4))
        return false;
    uint64_t count = field(mapping + 1, n), lcn = field(mapping + 1 + n, m);
    uint64_t allocated = u64(a + 40), logical = u64(a + 48);
    if (!fits(src, lcn, count) || u64(a + 24) != count - 1 ||
        allocated != count * PAGE || logical > allocated || u64(a + 56) != logical)
        return false;
    *run = (struct run){lcn * PAGE, lcn * PAGE + allocated, logical};
    return true;
}

static bool disjoint(const struct run *runs, unsigned count) {
    for (unsigned i = 0; i < count; ++i)
        for (unsigned j = 0; j < i; ++j)
            if (runs[i].start < runs[j].end && runs[j].start < runs[i].end)
                return false;
    return true;
}

enum { RESERVED_PAGES = 4, PAGE_HEADER = 64, LOG_RECORD_HEADER = 48 };

static bool valid_lsn(uint64_t lsn, unsigned bits, uint64_t size) {
    uint64_t address = (lsn & ((UINT64_C(1) << bits) - 1)) * 8;
    return !lsn || (lsn <= INT64_MAX && address >= RESERVED_PAGES * PAGE &&
                    address < size && address % PAGE >= PAGE_HEADER);
}

struct restart_state {
    uint64_t current, oldest;
    uint32_t last_lsn_data_length;
    uint32_t restart_log_open_count;
    uint16_t client_sequence;
};

static bool restart(byte *page, uint64_t size, struct restart_state *state) {
    unsigned offset = u16(page + 24);
    if (memcmp(page, "RSTR", 4) || u64(page + 8) || u32(page + 16) != PAGE ||
        u32(page + 20) != PAGE || u16(page + 26) != 1 || u16(page + 28) != 1 ||
        offset % 8 || offset + 208 > 510 || !fixup(page, 8, 32, offset))
        return false;
    const byte *area = page + offset, *client = area + 48;
    state->last_lsn_data_length = u32(area + 32);
    state->restart_log_open_count = u32(area + 40);
    unsigned bits = 0;
    for (uint64_t units = size / 8; units; units >>= 1)
        ++bits;
    if (u16(area + 8) != 1 || u16(area + 10) != 0xffff || u16(area + 12) ||
        u16(area + 14) != 2 || u32(area + 16) != 64 - bits ||
        u16(area + 20) != 208 || u16(area + 22) != 48 || u64(area + 24) != size ||
        u16(area + 36) != LOG_RECORD_HEADER || u16(area + 38) != PAGE_HEADER ||
        u32(client + 16) != UINT32_MAX || u32(client + 28) != 8 ||
        memcmp(client + 32, "N\0T\0F\0S\0", 8))
        return false;
    /* journal_clean guarantees at least one full data page after the reserved pages. */
    uint64_t capacity = (size / PAGE - RESERVED_PAGES) * (PAGE - PAGE_HEADER);
    if (state->last_lsn_data_length > capacity - LOG_RECORD_HEADER)
        return false;
    state->current = u64(area);
    /* In the initial state there is no last record to carry data. */
    if (!state->current && state->last_lsn_data_length)
        return false;
    state->oldest = u64(client);
    state->client_sequence = u16(client + 20);
    uint64_t active = u64(client + 8);
    return valid_lsn(state->current, bits, size) && valid_lsn(active, bits, size) &&
           valid_lsn(state->oldest, bits, size) && state->oldest <= state->current &&
           active == state->current;
}

static bool journal_clean(struct source src, struct run log) {
    byte pages[2 * PAGE];
    struct restart_state first, second;
    return log.logical >= (RESERVED_PAGES + 1) * PAGE && !(log.logical % PAGE) &&
           log.end - log.start - log.logical <= PAGE &&
           read_at(src, log.start, pages, sizeof pages) &&
           restart(pages, log.logical, &first) &&
           restart(pages + PAGE, log.logical, &second) &&
           first.restart_log_open_count == second.restart_log_open_count &&
           first.client_sequence == second.client_sequence &&
           first.current == second.current && first.oldest == second.oldest &&
           first.last_lsn_data_length == second.last_lsn_data_length;
}

/* The only admitted leaf is empty or contains the single sleep file.
 * Check the index allocation, not just the first recognizable key. */
static bool directory(struct source src, byte *mft, uint32_t bitmap, struct run *sleep_run) {
    struct file root;
    unsigned size;
    if (!open_record(&root, mft, 5))
        return false;
    const byte *value = resident(&root, 0x90, &size);
    if (!value || !finished(&root) || size < 48 || u32(value) != 0x30 ||
        u32(value + 4) != 1 || u32(value + 8) != PAGE || u32(value + 12) != 1)
        return false;
    const byte *header = value + 16;
    unsigned end = u32(header + 4), allocated = u32(header + 8);
    if (u32(header) != 16 || u32(header + 12) || allocated != size - 16 ||
        end < 32 || end > allocated || allocated - end != 16)
        return false;
    const byte *last = header + end - 16;
    if (u64(last) || u16(last + 8) != 16 || u16(last + 10) ||
        u16(last + 12) != 2 || u16(last + 14))
        return false;
    if (end == 32)
        return bitmap == 0x2f;

    const byte *entry = header + 16;
    enum { KEY_SIZE = 66 + 24, ENTRY_SIZE = (16 + KEY_SIZE + 7) & ~7 };
    if (end != 32 + ENTRY_SIZE || u16(entry + 8) != ENTRY_SIZE ||
        u16(entry + 10) != KEY_SIZE || u32(entry + 12))
        return false;
    uint64_t number = u64(entry) & UINT64_C(0xffffffffffff);
    struct file child;
    /* MFT records 0 through 23 are reserved for NTFS metadata. */
    if (number < 24 || number >= 32 ||
        bitmap != (0x2f | (UINT32_C(1) << number)) ||
        !open_record(&child, mft, (unsigned)number) ||
        u16(child.record + 16) != u16(entry + 6))
        return false;
    const byte *key = entry + 16;
    /* Both FILE_NAME copies must describe a hidden system file with
     * no extended attributes or reparse tag in this fixture format. */
    enum { HIDDEN = 0x02, SYSTEM = 0x04 };
    uint64_t parent = ((uint64_t)u16(root.record + 16) << 48) | 5;
    const byte *name = resident(&child, 0x30, &size);
    if (!name || size != KEY_SIZE || name - child.record + 8 > 510 ||
        u64(key) != parent || u64(key + 40) != PAGE || u64(key + 48) != PAGE ||
        u32(key + 56) != (HIDDEN | SYSTEM) || u32(key + 60) != 0 ||
        key[64] != 12 || key[65] != 1 ||
        memcmp(name, key, KEY_SIZE) ||
        memcmp(key + 66, "h\0i\0b\0e\0r\0f\0i\0l\0.\0s\0y\0s\0", 24))
        return false;
    return stream(src, &child, sleep_run) && finished(&child) &&
           sleep_run->logical == PAGE && sleep_run->end - sleep_run->start == PAGE;
}

enum ntfs_health ntfs_diagnose_fd(int fd, uint64_t size) {
    struct stat status;
    if (size < 1024 * 1024 || size > 128 * 1024 * 1024 || size % PAGE ||
        fstat(fd, &status) || !S_ISREG(status.st_mode) || status.st_size != (off_t)size)
        return NTFS_UNKNOWN;

    struct source src = {fd, size};
    byte boot[SECTOR], backup[SECTOR];
    if (!read_at(src, 0, boot, SECTOR) || !boot_valid(boot, size) ||
        !read_at(src, size - SECTOR, backup, SECTOR) || memcmp(boot, backup, 510))
        return NTFS_UNKNOWN;
    bool missing = u16(backup + 510) == 0;
    if (!missing && u16(backup + 510) != 0xaa55)
        return NTFS_UNKNOWN;

    uint64_t table = u64(boot + 48), mirror = u64(boot + 56);
    byte mft[MFT_SIZE], copy[PAGE];
    if (!fits(src, table, MFT_SIZE / PAGE) || !fits(src, mirror, 1) ||
        !read_at(src, table * PAGE, mft, sizeof mft) ||
        !read_at(src, mirror * PAGE, copy, sizeof copy) || memcmp(mft, copy, PAGE))
        return NTFS_UNKNOWN;

    /* Compare raw mirrors before undoing any fixups in the private buffer. */
    struct file f;
    struct run runs[4] = {0};
    unsigned length;
    if (!open_record(&f, mft, 0) || !stream(src, &f, &runs[0]) ||
        runs[0].start != table * PAGE || runs[0].logical != MFT_SIZE)
        return NTFS_UNKNOWN;
    const byte *bits = resident(&f, 0xb0, &length);
    if (!bits || length != 4 || !finished(&f) || f.cursor + 4 > 510)
        return NTFS_UNKNOWN;
    uint32_t bitmap = u32(bits);
    for (unsigned i = 0; i < 32; ++i)
        if ((mft[i * RECORD + 22] & 1u) != ((bitmap >> i) & 1u))
            return NTFS_UNKNOWN;

    if (!open_record(&f, mft, 1) || !stream(src, &f, &runs[1]) || !finished(&f) ||
        runs[1].start != mirror * PAGE || runs[1].logical != PAGE ||
        runs[1].end - runs[1].start != PAGE ||
        !open_record(&f, mft, 2) || !stream(src, &f, &runs[2]) || !finished(&f) ||
        !open_record(&f, mft, 3))
        return NTFS_UNKNOWN;
    const byte *info = resident(&f, 0x70, &length);
    if (!info || length != 12 || f.cursor > 510 || !finished(&f) ||
        u64(info) || u16(info + 10) > 1)
        return NTFS_UNKNOWN;
    bool unsupported = info[8] == 4 && info[9] == 0;
    if (!unsupported && (info[8] != 3 || info[9] != 1))
        return NTFS_UNKNOWN;
    if (!directory(src, mft, bitmap, &runs[3]) ||
        !disjoint(runs, runs[3].logical ? 4 : 3) || !journal_clean(src, runs[2]))
        return NTFS_UNKNOWN;

    if (runs[3].logical) {
        byte signature[4];
        if (!read_at(src, runs[3].start, signature, sizeof signature) ||
            (memcmp(signature, "hibr", 4) && memcmp(signature, "wake", 4)))
            return NTFS_UNKNOWN;
        return HIBERNATED;
    }
    if (unsupported)
        return UNSUPPORTED;
    if (u16(info + 10))
        return DIRTY;
    return missing ? BAD_BACKUP_BOOT : HEALTHY;
}
