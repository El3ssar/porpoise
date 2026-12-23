#pragma once
#include <stddef.h>

// No path, descriptor or writable backing store. Called only after pinning the fixture.
int inspect_snapshot(const void *bytes, size_t length);
int is_virtual_mac(void);
int lab_disc_present(void);
