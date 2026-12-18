#import "bridge.h"
#import <CoreGraphics/CoreGraphics.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <dlfcn.h>
#import <os/lock.h>

// Zero-Stream Single-Shot Window Thumbnail Engine:
// - NEVER opens a persistent SCStream (so macOS never thinks we are continuously recording!)
// - Stores downscaled thumbnails (max 480x300 px -> ~450 KB each instead of 20 MB Retina frames)
// - Bounded LRU cache (max 64 windows) + instant eviction on window close
// - Supports Zero Screen Recording mode (0 capture calls -> 0 macOS privacy alerts)

typedef uint32_t CGSConnectionID;
typedef uint32_t CGSWindowID;
typedef uint32_t CGSWindowCaptureOptions;

// Private SkyLight capture flags:
//   1 << 9  (0x0200) = nominal resolution (1x logical pixels — 4x faster than 2x Retina)
//   1 << 11 (0x0800) = ignore global clip shape (captures occluded/background windows cleanly)
static const CGSWindowCaptureOptions kWinTabCaptureFlags = (1u << 9) | (1u << 11);

typedef CGSConnectionID (*SLSMainConnectionID_fn)(void);
typedef CFArrayRef (*CGSHWCaptureWindowList_fn)(CGSConnectionID cid,
                                                const CGSWindowID *windowList,
                                                int windowCount,
                                                CGSWindowCaptureOptions options);

static SLSMainConnectionID_fn    fn_SLSMainConnectionID = NULL;
static CGSHWCaptureWindowList_fn fn_CGSHWCaptureWindowList = NULL;

static const CGFloat kThumbMaxWidth  = 480.0;
static const CGFloat kThumbMaxHeight = 300.0;
static const CFTimeInterval kFreshnessTTL = 1.5; // Skip recapture if snapshot < 1.5s old
static const NSUInteger kMaxCachedThumbs  = 64;

@interface WinTabThumbEntry : NSObject
@property (nonatomic, assign) CGImageRef image;
@property (nonatomic, assign) CFAbsoluteTime capturedAt;
@property (nonatomic, assign) CFAbsoluteTime lastAccessAt;
@end

@implementation WinTabThumbEntry
- (void)setImage:(CGImageRef)img {
    if (_image != img) {
        if (_image) CGImageRelease(_image);
        _image = img ? CGImageRetain(img) : NULL;
    }
}
- (void)dealloc {
    if (_image) {
        CGImageRelease(_image);
        _image = NULL;
    }
}
@end

static os_unfair_lock g_cache_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSNumber *, WinTabThumbEntry *> *g_thumb_cache = nil;
static dispatch_queue_t g_capture_queue = NULL;

static void resolve_capture_symbols(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        if (skylight) {
            fn_SLSMainConnectionID = (SLSMainConnectionID_fn)dlsym(skylight, "SLSMainConnectionID");
            fn_CGSHWCaptureWindowList = (CGSHWCaptureWindowList_fn)dlsym(skylight, "CGSHWCaptureWindowList");
        }
    });
}

void wintab_capture_init(void) {
    resolve_capture_symbols();
    g_thumb_cache = [NSMutableDictionary dictionaryWithCapacity:32];
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0
    );
    g_capture_queue = dispatch_queue_create("com.wintab.capture", attr);
}

BOOL wintab_capture_has_permission(BOOL prompt) {
    if (prompt) {
        return CGRequestScreenCaptureAccess();
    }
    return CGPreflightScreenCaptureAccess();
}

static CGImageRef create_downscaled_image(CGImageRef src) {
    if (!src) return NULL;
    size_t sw = CGImageGetWidth(src);
    size_t sh = CGImageGetHeight(src);
    if (sw == 0 || sh == 0) return NULL;

    // Already within thumbnail bounds — keep directly.
    if ((CGFloat)sw <= kThumbMaxWidth && (CGFloat)sh <= kThumbMaxHeight) {
        return CGImageRetain(src);
    }

    CGFloat scaleW = kThumbMaxWidth / (CGFloat)sw;
    CGFloat scaleH = kThumbMaxHeight / (CGFloat)sh;
    CGFloat scale = fmin(scaleW, scaleH);
    size_t dw = (size_t)fmax(1.0, floor((CGFloat)sw * scale));
    size_t dh = (size_t)fmax(1.0, floor((CGFloat)sh * scale));

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        NULL,
        dw,
        dh,
        8,
        0,
        cs,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little
    );
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;

    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)dw, (CGFloat)dh), src);
    CGImageRef scaled = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return scaled;
}

static void store_thumbnail(uint32_t wid, CGImageRef downscaled) {
    if (!downscaled) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    os_unfair_lock_lock(&g_cache_lock);
    WinTabThumbEntry *entry = g_thumb_cache[@(wid)];
    if (!entry) {
        entry = [WinTabThumbEntry new];
        g_thumb_cache[@(wid)] = entry;
    }
    entry.image = downscaled;
    entry.capturedAt = now;
    entry.lastAccessAt = now;

    // Enforce bounded LRU cap.
    if (g_thumb_cache.count > kMaxCachedThumbs) {
        NSNumber *oldestKey = nil;
        CFAbsoluteTime oldestTime = DBL_MAX;
        for (NSNumber *k in g_thumb_cache) {
            WinTabThumbEntry *e = g_thumb_cache[k];
            if (e.lastAccessAt < oldestTime) {
                oldestTime = e.lastAccessAt;
                oldestKey = k;
            }
        }
        if (oldestKey) {
            [g_thumb_cache removeObjectForKey:oldestKey];
        }
    }
    os_unfair_lock_unlock(&g_cache_lock);
}

static BOOL is_thumbnail_fresh(uint32_t wid) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL fresh = NO;
    os_unfair_lock_lock(&g_cache_lock);
    WinTabThumbEntry *entry = g_thumb_cache[@(wid)];
    if (entry && entry.image && (now - entry.capturedAt) < kFreshnessTTL) {
        entry.lastAccessAt = now;
        fresh = YES;
    }
    os_unfair_lock_unlock(&g_cache_lock);
    return fresh;
}

CGImageRef _Nullable wintab_capture_get_cached(uint32_t window_id) {
    CGImageRef img = NULL;
    os_unfair_lock_lock(&g_cache_lock);
    WinTabThumbEntry *entry = g_thumb_cache[@(window_id)];
    if (entry && entry.image) {
        entry.lastAccessAt = CFAbsoluteTimeGetCurrent();
        img = CGImageRetain(entry.image);
    }
    os_unfair_lock_unlock(&g_cache_lock);
    return img;
}

// Primary fast capture: single-shot WindowServer hardware capture (~1-3ms per window, zero SCStream).
static CGImageRef capture_window_skylight(uint32_t wid) {
    resolve_capture_symbols();
    if (!fn_SLSMainConnectionID || !fn_CGSHWCaptureWindowList) return NULL;

    CGSConnectionID cid = fn_SLSMainConnectionID();
    if (cid == 0) return NULL;

    CGSWindowID list[1] = { wid };
    CFArrayRef images = fn_CGSHWCaptureWindowList(cid, list, 1, kWinTabCaptureFlags);
    if (!images) return NULL;

    CGImageRef result = NULL;
    if (CFArrayGetCount(images) > 0) {
        CGImageRef raw = (CGImageRef)CFArrayGetValueAtIndex(images, 0);
        if (raw && CGImageGetWidth(raw) > 1 && CGImageGetHeight(raw) > 1) {
            result = create_downscaled_image(raw);
        }
    }
    CFRelease(images);
    return result;
}

// Modern ScreenCaptureKit single-shot fallback (macOS 14+, NEVER opens a continuous SCStream).
static void capture_window_sck_fallback(uint32_t wid, void (^ _Nullable on_updated)(uint32_t)) {
    if (@available(macOS 14.0, *)) {
        [SCShareableContent getShareableContentExcludingDesktopWindows:YES
                                                   onScreenWindowsOnly:NO
                                                     completionHandler:^(SCShareableContent * _Nullable content, NSError * _Nullable error) {
            if (error || !content) return;
            SCWindow *target = nil;
            for (SCWindow *w in content.windows) {
                if (w.windowID == wid) {
                    target = w;
                    break;
                }
            }
            if (!target) return;

            SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
            SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
            CGFloat aspect = (target.frame.size.height > 1.0)
                ? (target.frame.size.width / target.frame.size.height)
                : 1.6;
            NSInteger wPx = (NSInteger)fmin(kThumbMaxWidth, fmax(160.0, target.frame.size.width));
            NSInteger hPx = (NSInteger)fmax(90.0, (CGFloat)wPx / fmax(0.25, aspect));
            if (hPx > (NSInteger)kThumbMaxHeight) {
                hPx = (NSInteger)kThumbMaxHeight;
                wPx = (NSInteger)fmax(120.0, (CGFloat)hPx * aspect);
            }
            cfg.width = wPx;
            cfg.height = hPx;
            cfg.showsCursor = NO;
            cfg.scalesToFit = YES;

            [SCScreenshotManager captureImageWithFilter:filter
                                          configuration:cfg
                                      completionHandler:^(CGImageRef _Nullable sampleImage, NSError * _Nullable capErr) {
                if (capErr || !sampleImage) return;
                CGImageRef scaled = create_downscaled_image(sampleImage);
                if (scaled) {
                    store_thumbnail(wid, scaled);
                    CGImageRelease(scaled);
                    if (on_updated) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            on_updated(wid);
                        });
                    }
                }
            }];
        }];
    }
}

void wintab_capture_single_async(uint32_t window_id, int32_t preview_mode, void (^ _Nullable on_updated)(uint32_t wid)) {
    if (preview_mode == WINTAB_PREVIEW_NO_SCREEN_RECORDING || window_id == 0) {
        return; // Strictly zero capture API calls in No Screen Recording mode!
    }
    if (!CGPreflightScreenCaptureAccess()) {
        return; // Never trigger surprise permission popups on background switches.
    }
    if (!g_capture_queue) return;

    dispatch_async(g_capture_queue, ^{
        @autoreleasepool {
            CGImageRef img = capture_window_skylight(window_id);
            if (img) {
                store_thumbnail(window_id, img);
                CGImageRelease(img);
                if (on_updated) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        on_updated(window_id);
                    });
                }
            }
        }
    });
}

void wintab_capture_batch_async(const uint32_t *window_ids, size_t count, int32_t preview_mode, void (^on_updated)(uint32_t wid)) {
    if (preview_mode == WINTAB_PREVIEW_NO_SCREEN_RECORDING || !window_ids || count == 0) {
        return; // Strictly zero capture API calls!
    }
    if (!CGPreflightScreenCaptureAccess()) {
        return;
    }
    if (!g_capture_queue) return;

    // Copy IDs for async block.
    NSMutableArray<NSNumber *> *idsToCapture = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; i++) {
        uint32_t wid = window_ids[i];
        if (wid != 0 && !is_thumbnail_fresh(wid)) {
            [idsToCapture addObject:@(wid)];
        }
    }
    if (idsToCapture.count == 0) return;

    dispatch_async(g_capture_queue, ^{
        @autoreleasepool {
            NSUInteger skylightSuccess = 0;
            for (NSNumber *num in idsToCapture) {
                uint32_t wid = num.unsignedIntValue;
                CGImageRef img = capture_window_skylight(wid);
                if (img) {
                    skylightSuccess++;
                    store_thumbnail(wid, img);
                    CGImageRelease(img);
                    if (on_updated) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            on_updated(wid);
                        });
                    }
                }
            }
            // If SkyLight returned nothing at all (e.g., future OS restriction), fall back to single-shot SCK.
            if (skylightSuccess == 0 && idsToCapture.count > 0) {
                NSUInteger limit = MIN(idsToCapture.count, (NSUInteger)12);
                for (NSUInteger i = 0; i < limit; i++) {
                    capture_window_sck_fallback(idsToCapture[i].unsignedIntValue, on_updated);
                }
            }
        }
    });
}

void wintab_capture_evict_except(const uint32_t *window_ids, size_t count) {
    if (!g_thumb_cache) return;
    NSMutableSet<NSNumber *> *alive = [NSMutableSet setWithCapacity:count];
    for (size_t i = 0; i < count; i++) {
        [alive addObject:@(window_ids[i])];
    }
    os_unfair_lock_lock(&g_cache_lock);
    NSArray<NSNumber *> *keys = [g_thumb_cache allKeys];
    for (NSNumber *k in keys) {
        if (![alive containsObject:k]) {
            [g_thumb_cache removeObjectForKey:k];
        }
    }
    os_unfair_lock_unlock(&g_cache_lock);
}

void wintab_capture_clear_all(void) {
    os_unfair_lock_lock(&g_cache_lock);
    [g_thumb_cache removeAllObjects];
    os_unfair_lock_unlock(&g_cache_lock);
}

NSUInteger wintab_capture_cache_count(void) {
    os_unfair_lock_lock(&g_cache_lock);
    NSUInteger c = g_thumb_cache.count;
    os_unfair_lock_unlock(&g_cache_lock);
    return c;
}

void wintab_macos_capture_thumbnails_async(const uint32_t *window_ids, size_t count, int32_t preview_mode) {
    wintab_capture_batch_async(window_ids, count, preview_mode, ^(uint32_t wid) {
        wintab_overlay_refresh_thumbnail(wid);
    });
}

void wintab_macos_capture_single_background(uint32_t window_id, int32_t preview_mode) {
    wintab_capture_single_async(window_id, preview_mode, nil);
}

void wintab_macos_evict_thumbnails_except(const uint32_t *window_ids, size_t count) {
    wintab_capture_evict_except(window_ids, count);
}

void wintab_macos_clear_thumbnail_cache(void) {
    wintab_capture_clear_all();
}
