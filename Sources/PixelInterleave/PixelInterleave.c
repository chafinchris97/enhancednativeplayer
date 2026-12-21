// Written with NEON intrinsics so the loops stay fast in an unoptimized (debug) build of
// the app: each intrinsic is one instruction even at -O0, and handles 8 or 16 samples.

#include "PixelInterleave.h"
#include <stdint.h>
#include <string.h>

#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

static inline uint16_t read_u16(const uint8_t *p) {
    uint16_t value;
    memcpy(&value, p, sizeof value);
    return value;
}

static inline void write_u16(uint8_t *p, uint16_t value) {
    memcpy(p, &value, sizeof value);
}

void pi_interleave_8(const uint8_t *cb, size_t cbStride,
                     const uint8_t *cr, size_t crStride,
                     uint8_t *dst, size_t dstStride,
                     size_t width, size_t height) {
    if (!cb || !cr || !dst || width == 0 || height == 0) return;
    if (width > SIZE_MAX / 2) return;
    if (cbStride < width || crStride < width || dstStride < width * 2) return;

    for (size_t y = 0; y < height; y++) {
        const uint8_t *u = cb + y * cbStride;
        const uint8_t *v = cr + y * crStride;
        uint8_t *out = dst + y * dstStride;
        size_t x = 0;
#if defined(__ARM_NEON)
        for (; x + 16 <= width; x += 16) {
            uint8x16x2_t pair;
            pair.val[0] = vld1q_u8(u + x);
            pair.val[1] = vld1q_u8(v + x);
            vst2q_u8(out + 2 * x, pair);
        }
#endif
        for (; x < width; x++) {
            out[2 * x] = u[x];
            out[2 * x + 1] = v[x];
        }
    }
}

void pi_interleave_16(const uint16_t *cb, size_t cbStride,
                      const uint16_t *cr, size_t crStride,
                      uint16_t *dst, size_t dstStride,
                      size_t width, size_t height, int bits) {
    if (!cb || !cr || !dst || width == 0 || height == 0) return;
    if (bits < 1 || bits > 16) return;
    if (width > SIZE_MAX / 4) return;
    if (cbStride < width * 2 || crStride < width * 2 || dstStride < width * 4) return;

    const int shift = 16 - bits;
    const int aligned = (((uintptr_t)cb | (uintptr_t)cr | (uintptr_t)dst | cbStride | crStride | dstStride) & 1) == 0;
    for (size_t y = 0; y < height; y++) {
        const uint8_t *ub = (const uint8_t *)cb + y * cbStride;
        const uint8_t *vb = (const uint8_t *)cr + y * crStride;
        uint8_t *outb = (uint8_t *)dst + y * dstStride;
        size_t x = 0;
#if defined(__ARM_NEON)
        if (aligned) {
            const uint16_t *u = (const uint16_t *)ub;
            const uint16_t *v = (const uint16_t *)vb;
            uint16_t *out = (uint16_t *)outb;
            const int16x8_t amount = vdupq_n_s16((int16_t)shift);
            for (; x + 8 <= width; x += 8) {
                uint16x8x2_t pair;
                pair.val[0] = vshlq_u16(vld1q_u16(u + x), amount);
                pair.val[1] = vshlq_u16(vld1q_u16(v + x), amount);
                vst2q_u16(out + 2 * x, pair);
            }
        }
#endif
        for (; x < width; x++) {
            write_u16(outb + 4 * x, (uint16_t)(read_u16(ub + 2 * x) << shift));
            write_u16(outb + 4 * x + 2, (uint16_t)(read_u16(vb + 2 * x) << shift));
        }
    }
}

void pi_shift_16(const uint16_t *src, size_t srcStride,
                 uint16_t *dst, size_t dstStride,
                 size_t width, size_t height, int bits) {
    if (!src || !dst || width == 0 || height == 0) return;
    if (bits < 1 || bits > 16) return;
    if (width > SIZE_MAX / 2) return;
    if (srcStride < width * 2 || dstStride < width * 2) return;

    const int shift = 16 - bits;
    const int aligned = (((uintptr_t)src | (uintptr_t)dst | srcStride | dstStride) & 1) == 0;
    for (size_t y = 0; y < height; y++) {
        const uint8_t *inb = (const uint8_t *)src + y * srcStride;
        uint8_t *outb = (uint8_t *)dst + y * dstStride;
        size_t x = 0;
#if defined(__ARM_NEON)
        if (aligned) {
            const uint16_t *in = (const uint16_t *)inb;
            uint16_t *out = (uint16_t *)outb;
            const int16x8_t amount = vdupq_n_s16((int16_t)shift);
            for (; x + 8 <= width; x += 8) {
                vst1q_u16(out + x, vshlq_u16(vld1q_u16(in + x), amount));
            }
        }
#endif
        for (; x < width; x++) {
            write_u16(outb + 2 * x, (uint16_t)(read_u16(inb + 2 * x) << shift));
        }
    }
}

void pi_copy_8(const uint8_t *src, size_t srcStride,
               uint8_t *dst, size_t dstStride,
               size_t width, size_t height) {
    if (!src || !dst || width == 0 || height == 0) return;
    if (srcStride < width || dstStride < width) return;

    for (size_t y = 0; y < height; y++) {
        memcpy(dst + y * dstStride, src + y * srcStride, width);
    }
}
