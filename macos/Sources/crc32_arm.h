#ifndef CRC32_ARM_H
#define CRC32_ARM_H

#include <stdint.h>
#include <stddef.h>

/// Hardware-accelerated CRC32 hash of strided samples from a buffer.
/// Uses ARM CRC32 instructions (8 bytes per sample) for ~5-10x speedup over scalar FNV-1a.
uint32_t frame_crc32_strided(const void *data, size_t len, size_t stride);

#endif
