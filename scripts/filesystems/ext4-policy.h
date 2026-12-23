#ifndef PORPOISE_EXT4_POLICY_H
#define PORPOISE_EXT4_POLICY_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>

// Admission screening only. No result authorizes a mount, journal replay, or
// repair. A clean superblock cannot prove the integrity of the journal or inodes.
enum ext4_screen {
    EXT4_INVALID, EXT4_UNSUPPORTED, EXT4_UNCLEAN, EXT4_CHECKSUM_ERROR,
    EXT4_READ_ONLY_CANDIDATE
};

static inline uint32_t ext4_le16(const uint8_t *p) {
    return p[0] | ((uint32_t)p[1] << 8);
}

static inline uint32_t ext4_le32(const uint8_t *p) {
    return ext4_le16(p) | (ext4_le16(p + 2) << 16);
}

// ext4 metadata_csum uses CRC32C over the first 1020 bytes, with no final XOR.
static inline uint32_t ext4_super_crc(const uint8_t *s) {
    uint32_t crc = UINT32_MAX;
    for (size_t i = 0; i < 1020; ++i) {
        crc ^= s[i];
        for (int bit = 0; bit < 8; ++bit)
            crc = (crc >> 1) ^ ((crc & 1) ? UINT32_C(0x82f63b78) : 0);
    }
    return crc;
}

// Input is the beginning of a partition, never an untrusted offset into a disk.
static inline enum ext4_screen ext4_screen_header(const uint8_t *header, size_t length, uint64_t capacity) {
    if (!header || length < 2048 || length > capacity ||
        (!memcmp(header + 3, "NTFS    ", 8) && header[510] == 0x55 && header[511] == 0xaa))
        return EXT4_INVALID;
    const uint8_t *s = header + 1024;
    if (ext4_le16(s + 56) != 0xef53 || ext4_le16(s + 90) != 0 ||
        !memcmp(s + 104, (uint8_t[16]){0}, 16)) return EXT4_INVALID;
    uint32_t compat = ext4_le32(s + 92);
    uint32_t incompat = ext4_le32(s + 96);
    uint32_t ro = ext4_le32(s + 100);
    // Exact clean state. Reject replay, external journals, old and new orphan
    // indicators, and recorded filesystem errors, even on a nominally clean FS.
    if (ext4_le16(s + 58) != 1 || (incompat & 0x0c) || (ro & 0x10000) ||
        ext4_le32(s + 228) || ext4_le32(s + 232) || ext4_le32(s + 404))
        return EXT4_UNCLEAN;
    // Narrow Linux dynamic-revision profile. Require internal journal inode 8,
    // extents, file types and metadata checksums. Allow only ext_attr, resize,
    // dir_index, 64bit, flex_bg, sparse_super, large/huge_file, dir_nlink and
    // extra_isize in addition. Unknown compatible features are not trusted.
    if (ext4_le32(s + 72) != 0 || ext4_le32(s + 76) != 1 ||
        !(compat & 4) || (compat & ~0x3cu) || (incompat & 0x42) != 0x42 ||
        (incompat & ~0x2c2u) || !(ro & 0x400) || (ro & ~0x46bu) ||
        s[373] != 1 || ext4_le32(s + 224) != 8 || memcmp(s + 208, (uint8_t[16]){0}, 16))
        return EXT4_UNSUPPORTED;
    if (ext4_super_crc(s) != ext4_le32(s + 1020)) return EXT4_CHECKSUM_ERROR;

    uint32_t shift = ext4_le32(s + 24);
    if (shift > 2 || ext4_le32(s + 28) != shift) return EXT4_UNSUPPORTED;
    uint32_t block = 1024u << shift;
    uint32_t first = ext4_le32(s + 20);
    uint32_t per_group = ext4_le32(s + 32), per_inode_group = ext4_le32(s + 40);
    uint32_t inodes = ext4_le32(s);
    uint64_t blocks = ext4_le32(s + 4) | ((uint64_t)ext4_le32(s + 336) << 32);
    uint64_t free_blocks = ext4_le32(s + 12) | ((uint64_t)ext4_le32(s + 344) << 32);
    uint64_t reserved = ext4_le32(s + 8) | ((uint64_t)ext4_le32(s + 340) << 32);
    uint32_t descriptor = ext4_le16(s + 254);
    if (incompat & 0x80) {
        if (descriptor != 64) return EXT4_UNSUPPORTED;
    } else if (descriptor || (blocks >> 32) || (reserved >> 32) || (free_blocks >> 32)) {
        return EXT4_INVALID;
    }
    if (first != (shift == 0) || blocks < 1024 || blocks > capacity / block ||
        reserved > blocks || free_blocks >= blocks || ext4_le32(s + 16) >= inodes ||
        per_group != block * 8 || ext4_le32(s + 36) != per_group ||
        per_inode_group < 11 || per_inode_group > block * 8 ||
        ext4_le16(s + 88) != 256 || ext4_le32(s + 84) != 11 ||
        inodes != ((blocks - first - 1) / per_group + 1) * per_inode_group)
        return EXT4_INVALID;
    return EXT4_READ_ONLY_CANDIDATE;
}

#endif
