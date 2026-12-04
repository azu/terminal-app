#import "CGVirtualDisplayPrivate.h"
#include <fcntl.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

tapp_dirty_box_t tapp_find_dirty_box(
    const uint8_t *src, size_t src_bpr,
    const uint8_t *prev, size_t prev_bpr,
    int32_t rx0, int32_t ry0, int32_t rx1, int32_t ry1
) {
    tapp_dirty_box_t empty = {0, 0, 0, 0, 0};
    if (rx1 <= rx0 || ry1 <= ry0) return empty;

    int32_t minY = ry1, maxY = -1;
    int32_t minX = rx1, maxX = -1;
    const int32_t startByte = rx0 * 4;
    const int32_t endByte = rx1 * 4;

    for (int32_t y = ry0; y < ry1; y++) {
        const uint8_t *s = src + (size_t)y * src_bpr;
        const uint8_t *p = prev + (size_t)y * prev_bpr;
        int32_t firstDiff = -1;
        int32_t x = startByte;

#if defined(__ARM_NEON)
        for (; x + 64 <= endByte; x += 64) {
            uint8x16_t d0 = veorq_u8(vld1q_u8(s + x),      vld1q_u8(p + x));
            uint8x16_t d1 = veorq_u8(vld1q_u8(s + x + 16), vld1q_u8(p + x + 16));
            uint8x16_t d2 = veorq_u8(vld1q_u8(s + x + 32), vld1q_u8(p + x + 32));
            uint8x16_t d3 = veorq_u8(vld1q_u8(s + x + 48), vld1q_u8(p + x + 48));
            uint8x16_t o = vorrq_u8(vorrq_u8(d0, d1), vorrq_u8(d2, d3));
            if (vmaxvq_u32(vreinterpretq_u32_u8(o)) != 0) {
                firstDiff = x;
                break;
            }
        }
#endif
        if (firstDiff < 0) {
            for (; x < endByte; x += 4) {
                if (*(const uint32_t *)(s + x) != *(const uint32_t *)(p + x)) {
                    firstDiff = x;
                    break;
                }
            }
        }
        if (firstDiff < 0) continue;

        int32_t lx = firstDiff;
        while (lx < endByte && *(const uint32_t *)(s + lx) == *(const uint32_t *)(p + lx)) {
            lx += 4;
        }
        int32_t rx = endByte;
#if defined(__ARM_NEON)
        while (rx - 64 >= lx) {
            int32_t off = rx - 64;
            uint8x16_t d0 = veorq_u8(vld1q_u8(s + off),      vld1q_u8(p + off));
            uint8x16_t d1 = veorq_u8(vld1q_u8(s + off + 16), vld1q_u8(p + off + 16));
            uint8x16_t d2 = veorq_u8(vld1q_u8(s + off + 32), vld1q_u8(p + off + 32));
            uint8x16_t d3 = veorq_u8(vld1q_u8(s + off + 48), vld1q_u8(p + off + 48));
            uint8x16_t o = vorrq_u8(vorrq_u8(d0, d1), vorrq_u8(d2, d3));
            if (vmaxvq_u32(vreinterpretq_u32_u8(o)) != 0) break;
            rx -= 64;
        }
#endif
        while (rx > lx && *(const uint32_t *)(s + rx - 4) == *(const uint32_t *)(p + rx - 4)) {
            rx -= 4;
        }

        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
        int32_t px0 = lx >> 2;
        int32_t px1 = rx >> 2;
        if (px0 < minX) minX = px0;
        if (px1 > maxX) maxX = px1;
    }

    if (maxY < minY) return empty;
    tapp_dirty_box_t out = {minX, minY, maxX, maxY + 1, 1};
    return out;
}

void tapp_swizzle_bgra_rgba(
    const uint8_t *src, size_t src_bpr,
    uint8_t *dst, size_t dst_bpr,
    int32_t width, int32_t height,
    int32_t fill_corners,
    uint32_t fill_rgba
) {
    if (width <= 0 || height <= 0) return;
    const int32_t n = width * 4;
#if defined(__ARM_NEON)
    const uint8x16_t tbl = {2, 1, 0, 3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15};
#endif
    for (int32_t y = 0; y < height; y++) {
        const uint8_t *s = src + (size_t)y * src_bpr;
        uint8_t *d = dst + (size_t)y * dst_bpr;
        int32_t x = 0;
#if defined(__ARM_NEON)
        for (; x + 64 <= n; x += 64) {
            vst1q_u8(d + x,      vqtbl1q_u8(vld1q_u8(s + x),      tbl));
            vst1q_u8(d + x + 16, vqtbl1q_u8(vld1q_u8(s + x + 16), tbl));
            vst1q_u8(d + x + 32, vqtbl1q_u8(vld1q_u8(s + x + 32), tbl));
            vst1q_u8(d + x + 48, vqtbl1q_u8(vld1q_u8(s + x + 48), tbl));
        }
        for (; x + 16 <= n; x += 16) {
            vst1q_u8(d + x, vqtbl1q_u8(vld1q_u8(s + x), tbl));
        }
#endif
        for (; x < n; x += 4) {
            d[x]     = s[x + 2];
            d[x + 1] = s[x + 1];
            d[x + 2] = s[x];
            d[x + 3] = s[x + 3];
        }
    }

    // Fill macOS rounded window corner alpha cutouts cleanly over the window's own chrome color (~2 µs).
    if (fill_corners) {
        const uint8_t fr = (uint8_t)(fill_rgba & 0xff);
        const uint8_t fg = (uint8_t)((fill_rgba >> 8) & 0xff);
        const uint8_t fb = (uint8_t)((fill_rgba >> 16) & 0xff);
        for (int32_t y = 0; y < height; y++) {
            // Only touch edge rows unless full-pane has transparent pixels at borders
            int isEdgeRow = (y < 28 || y >= height - 28);
            if (!isEdgeRow) continue;
            uint8_t *d = dst + (size_t)y * dst_bpr;
            for (int32_t x = 0; x < width; x++) {
                if (x >= 28 && x < width - 28 && y >= 4 && y < height - 4) {
                    x = width - 29;
                    continue;
                }
                uint8_t *p = d + x * 4;
                uint8_t a = p[3];
                if (a < 255) {
                    uint32_t inv = 255 - a;
                    // Premultiplied BGRA from ScreenCaptureKit: dst = src + bg * (1 - a)
                    p[0] = (uint8_t)(((uint32_t)p[0] + (uint32_t)fr * inv / 255) > 255 ? 255 : ((uint32_t)p[0] + (uint32_t)fr * inv / 255));
                    p[1] = (uint8_t)(((uint32_t)p[1] + (uint32_t)fg * inv / 255) > 255 ? 255 : ((uint32_t)p[1] + (uint32_t)fg * inv / 255));
                    p[2] = (uint8_t)(((uint32_t)p[2] + (uint32_t)fb * inv / 255) > 255 ? 255 : ((uint32_t)p[2] + (uint32_t)fb * inv / 255));
                    p[3] = 255;
                }
            }
        }
    }
}

void * _Nullable tapp_ring_map(const char *path, size_t size) {
    if (size == 0) return NULL;
    int fd = open(path, O_CREAT | O_RDWR | O_TRUNC, 0600);
    if (fd < 0) return NULL;
    if (ftruncate(fd, (off_t)size) != 0) {
        close(fd);
        unlink(path);
        return NULL;
    }
    void *ptr = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED) {
        unlink(path);
        return NULL;
    }
    // Pre-fault every page once up front so frame blits suffer zero VM page faults.
    memset(ptr, 0, size);
    return ptr;
}

void tapp_ring_unmap(void *addr, size_t size, const char * _Nullable unlink_path) {
    if (addr != NULL && size > 0) {
        munmap(addr, size);
    }
    if (unlink_path != NULL) {
        unlink(unlink_path);
    }
}

void * _Nullable tapp_shm_create(const char *name, size_t size) {
    if (size == 0) return NULL;
    int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    if (fd < 0) {
        shm_unlink(name);
        fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
        if (fd < 0) return NULL;
    }
    if (ftruncate(fd, (off_t)size) != 0) {
        close(fd);
        shm_unlink(name);
        return NULL;
    }
    void *ptr = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED) {
        shm_unlink(name);
        return NULL;
    }
    return ptr;
}

void tapp_shm_unmap(void *addr, size_t size) {
    if (addr != NULL && size > 0) {
        munmap(addr, size);
    }
}
