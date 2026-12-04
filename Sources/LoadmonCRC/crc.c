// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0
#include "LoadmonCRC.h"
#include <string.h>
#if defined(__aarch64__)
#include <arm_acle.h>
#endif

uint32_t loadmon_crc32c(const void *data, size_t size) {
    const unsigned char *cursor = data;
    uint32_t crc = UINT32_MAX;
#if defined(__aarch64__)
    while (size >= sizeof(uint64_t)) {
        uint64_t word;
        memcpy(&word, cursor, sizeof(word));
        crc = __crc32cd(crc, word);
        cursor += sizeof(word);
        size -= sizeof(word);
    }
    while (size-- > 0) crc = __crc32cb(crc, *cursor++);
#else
    while (size-- > 0) {
        crc ^= *cursor++;
        for (int bit = 0; bit < 8; ++bit) {
            crc = (crc >> 1) ^ (0x82f63b78u & (0u - (crc & 1u)));
        }
    }
#endif
    return ~crc;
}
