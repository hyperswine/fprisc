#include <stdint.h>
#include <stddef.h>

// A pixel is 0xAARRGGBB. Preserve alpha and round each RGB channel to nearest.
static uint32_t tint_pixel(uint32_t pixel, uint32_t tint, uint32_t weight) {
    uint32_t out = pixel & 0xff000000u;
    for (unsigned shift = 0; shift < 24; shift += 8) {
        uint32_t src = (pixel >> shift) & 255u, dst = (tint >> shift) & 255u;
        out |= ((src * (255u - weight) + dst * weight + 127u) / 255u) << shift;
    }
    return out;
}

#ifdef __APPLE__
extern int sol_metal_tint(int64_t *, size_t, uint32_t, uint32_t);
#endif
// 0 CPU, 1 Metal, -1 unavailable/failed, -2 invalid pixel.
int sol_pixel_tint(int64_t *pixels, size_t count, uint32_t tint, uint32_t weight, int mode) {
    for (size_t i = 0; i < count; ++i)
        if ((uint64_t)pixels[i] > UINT32_MAX) return -2;
#ifdef __APPLE__
    if (mode && count && sol_metal_tint(pixels, count, tint, weight)) return 1;
#endif
    if (mode == 2 && count) return -1;
    for (size_t i = 0; i < count; ++i) pixels[i] = tint_pixel(pixels[i], tint, weight);
    return 0;
}
