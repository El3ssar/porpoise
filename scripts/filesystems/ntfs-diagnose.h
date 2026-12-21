#ifndef PORPOISE_NTFS_DIAGNOSE_H
#define PORPOISE_NTFS_DIAGNOSE_H
#include "ntfs-policy.h"

/* Offline evidence for generated regular files only. The caller retains fd. */
enum ntfs_health ntfs_diagnose_fd(int fd, uint64_t size);
#endif
