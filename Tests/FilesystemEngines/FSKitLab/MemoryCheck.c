// Hosted test only. Receive the Windows seed through a pipe, with no disk paths.
#include "MemoryTrial.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int main(void) {
    const size_t size = 64 << 20;
    struct stat input, output;
    if (getuid() == 0 || getuid() != geteuid() || fstat(STDIN_FILENO, &input) ||
        fstat(STDOUT_FILENO, &output) || !S_ISFIFO(input.st_mode) || !S_ISFIFO(output.st_mode)) return 1;
    unsigned char *seed = malloc(size), *copy = malloc(size);
    if (!seed || !copy || fread(seed, 1, size, stdin) != size ||
        getchar() != EOF || ferror(stdin)) return 2;
    memcpy(copy, seed, size);
    if (!memory_trial(copy, size, 1)) return 3;
    memcpy(copy, seed, size);
    if (!memory_trial(copy, size, 0) || !memcmp(copy, seed, size)) return 4;
    if (fwrite(copy, 1, size, stdout) != size || fflush(stdout)) return 5;
    free(copy);
    free(seed);
    return 0;
}
