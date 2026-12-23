// Only the first 4096 bytes of a generated 64 MiB image are passed over stdin.
// No paths, devices or mounts. Admission is never write authorization.
#include "../../scripts/filesystems/ext4-policy.h"
#include <stdio.h>

int main(void) {
    uint8_t bytes[4096];
    if (fread(bytes, 1, sizeof bytes, stdin) != sizeof bytes || fgetc(stdin) != EOF || ferror(stdin)) return 1;
    switch (ext4_screen_header(bytes, sizeof bytes, 64u * 1024 * 1024)) {
        case EXT4_READ_ONLY_CANDIDATE: puts("candidate"); break;
        case EXT4_UNSUPPORTED: puts("unsupported"); break;
        case EXT4_CHECKSUM_ERROR: puts("checksum"); break;
        case EXT4_UNCLEAN: puts("unclean"); break;
        default: return 1;
    }
    return 0;
}
