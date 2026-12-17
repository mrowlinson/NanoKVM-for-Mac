#include "crc32_arm.h"
#include <stddef.h>
#include <stdint.h>
// No <string.h>: built with a bare clang invocation; __builtin_memcpy only.

#if defined(__ARM_FEATURE_CRC32) || defined(__aarch64__)
#include <arm_acle.h>
#define HAVE_HW_CRC32 1
#endif

// Strided CRC32C (Castagnoli, reflected — matches __crc32d semantics).
// Index-based bounds: never forms a pointer past one-past-the-end.
// stride == 0 falls back to a dense 8-byte stride.
uint32_t frame_crc32_strided(const void *data, size_t len, size_t stride) {
    uint32_t crc = ~(uint32_t)0;
    const uint8_t *p = (const uint8_t *)data;
    if (!p || len < 8) return crc;
    if (stride == 0) stride = 8;

#ifdef HAVE_HW_CRC32
    for (size_t i = 0; i <= len - 8; i += stride) {
        uint64_t val;
        __builtin_memcpy(&val, p + i, 8);  // safe unaligned load
        crc = __crc32d(crc, val);
        if (stride > len - i) break;  // overflow-safe advance guard
    }
#else
    // Scalar CRC32C fallback (x86_64/universal builds without ARM CRC).
    for (size_t i = 0; i <= len - 8; i += stride) {
        uint64_t val;
        __builtin_memcpy(&val, p + i, 8);
        for (int b = 0; b < 8; b++) {
            crc ^= (uint8_t)(val >> (b * 8));
            for (int bit = 0; bit < 8; bit++) {
                crc = (crc & 1) ? (0x82F63B78u ^ (crc >> 1)) : (crc >> 1);
            }
        }
        if (stride > len - i) break;
    }
#endif
    return crc;
}
