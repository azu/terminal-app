#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdint.h>
#include <stddef.h>

NS_ASSUME_NONNULL_BEGIN

@class CGVirtualDisplay;

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic) dispatch_queue_t queue;
@property(retain, nonatomic) NSString *name;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(nonatomic) CGPoint whitePoint;
@property(nonatomic) CGPoint redPrimary;
@property(nonatomic) CGPoint greenPrimary;
@property(nonatomic) CGPoint bluePrimary;
@property(copy, nonatomic, nullable) void (^terminationHandler)(id, CGVirtualDisplay *);
@end

@interface CGVirtualDisplayMode : NSObject
@property(readonly, nonatomic) double refreshRate;
@property(readonly, nonatomic) unsigned int height;
@property(readonly, nonatomic) unsigned int width;
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(retain, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@property(nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
@property(readonly, nonatomic) unsigned int displayID;
@property(readonly, nonatomic) unsigned int hiDPI;
@property(readonly, nonatomic) NSArray *modes;
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

NS_ASSUME_NONNULL_END

typedef struct {
    int32_t x0;
    int32_t y0;
    int32_t x1;
    int32_t y1;
    int32_t dirty;
} tapp_dirty_box_t;

/// ARM64 NEON 64-byte SIMD tight dirty bounding-box detector within [rx0, rx1) x [ry0, ry1).
/// Compares two 32-bit BGRA buffers directly with zero copies.
tapp_dirty_box_t tapp_find_dirty_box(
    const uint8_t * _Nonnull src, size_t src_bpr,
    const uint8_t * _Nonnull prev, size_t prev_bpr,
    int32_t rx0, int32_t ry0, int32_t rx1, int32_t ry1
);

/// ARM64 NEON 64-byte SIMD BGRA -> packed RGBA swizzle.
/// When `fill_corners` is non-zero, transparent rounded-corner cutouts (alpha < 255) are
/// alpha-composited over the window's own top/bottom edge color so terminal background never bleeds through.
void tapp_swizzle_bgra_rgba(
    const uint8_t * _Nonnull src, size_t src_bpr,
    uint8_t * _Nonnull dst, size_t dst_bpr,
    int32_t width, int32_t height,
    int32_t fill_corners,
    uint32_t fill_rgba
);

/// Creates and pre-faults a persistent mmap'd file for zero-syscall Kitty `t=f` transfers.
void * _Nullable tapp_ring_map(const char * _Nonnull path, size_t size);
void tapp_ring_unmap(void * _Nonnull addr, size_t size, const char * _Nullable unlink_path);

/// Fallback POSIX shared memory (`t=s`) helpers.
void * _Nullable tapp_shm_create(const char * _Nonnull name, size_t size);
void tapp_shm_unmap(void * _Nonnull addr, size_t size);
