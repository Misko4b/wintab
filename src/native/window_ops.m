#import "bridge.h"
#import <ApplicationServices/ApplicationServices.h>
#import <dlfcn.h>
#import <os/lock.h>

// Dynamically resolved private SkyLight / ApplicationServices symbols
typedef uint32_t CGSConnectionID;
typedef uint64_t CGSSpaceID;

typedef CGSConnectionID (*SLSMainConnectionID_fn)(void);
typedef CGSSpaceID (*SLSGetActiveSpace_fn)(CGSConnectionID cid);
typedef int (*SLSSpaceGetType_fn)(CGSConnectionID cid, CGSSpaceID sid);
typedef CFArrayRef (*SLSCopyManagedDisplaySpaces_fn)(CGSConnectionID cid);
typedef CFArrayRef (*SLSCopySpacesForWindows_fn)(CGSConnectionID cid, int mask, CFArrayRef windowIDs);
typedef CGError (*SLPSSetFrontProcessWithOptions_fn)(const ProcessSerialNumber *psn, uint32_t wid, uint32_t mode);
typedef CGError (*SLPSPostEventRecordTo_fn)(const ProcessSerialNumber *psn, uint8_t *bytes);
typedef AXError (*AXUIElementGetWindow_fn)(AXUIElementRef element, CGWindowID *outWid);
typedef OSStatus (*GetProcessForPID_fn)(pid_t pid, ProcessSerialNumber *psn);

static SLSMainConnectionID_fn             fn_SLSMainConnectionID = NULL;
static SLSGetActiveSpace_fn               fn_SLSGetActiveSpace = NULL;
static SLSSpaceGetType_fn                 fn_SLSSpaceGetType = NULL;
static SLSCopyManagedDisplaySpaces_fn     fn_SLSCopyManagedDisplaySpaces = NULL;
static SLSCopySpacesForWindows_fn         fn_SLSCopySpacesForWindows = NULL;
static SLPSSetFrontProcessWithOptions_fn  fn_SLPSSetFrontProcessWithOptions = NULL;
static SLPSPostEventRecordTo_fn           fn_SLPSPostEventRecordTo = NULL;
static AXUIElementGetWindow_fn            fn_AXUIElementGetWindow = NULL;
static GetProcessForPID_fn                fn_GetProcessForPID = NULL;

static const int kCGSSpaceTypeFullscreen = 4;

static void resolve_private_symbols(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        if (skylight) {
            fn_SLSMainConnectionID = (SLSMainConnectionID_fn)dlsym(skylight, "SLSMainConnectionID");
            fn_SLSGetActiveSpace = (SLSGetActiveSpace_fn)dlsym(skylight, "SLSGetActiveSpace");
            fn_SLSSpaceGetType = (SLSSpaceGetType_fn)dlsym(skylight, "SLSSpaceGetType");
            fn_SLSCopyManagedDisplaySpaces = (SLSCopyManagedDisplaySpaces_fn)dlsym(skylight, "SLSCopyManagedDisplaySpaces");
            fn_SLSCopySpacesForWindows = (SLSCopySpacesForWindows_fn)dlsym(skylight, "SLSCopySpacesForWindows");
            fn_SLPSSetFrontProcessWithOptions = (SLPSSetFrontProcessWithOptions_fn)dlsym(skylight, "_SLPSSetFrontProcessWithOptions");
            fn_SLPSPostEventRecordTo = (SLPSPostEventRecordTo_fn)dlsym(skylight, "SLPSPostEventRecordTo");
        }
        void *appServices = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY);
        if (appServices) {
            fn_AXUIElementGetWindow = (AXUIElementGetWindow_fn)dlsym(appServices, "_AXUIElementGetWindow");
            fn_GetProcessForPID = (GetProcessForPID_fn)dlsym(appServices, "GetProcessForPID");
        }
    });
}

@interface WinTabAXMeta : NSObject
@property (nonatomic, assign) uint32_t windowId;
@property (nonatomic, assign) pid_t pid;
@property (nonatomic, copy)   NSString *title;
@property (nonatomic, assign) BOOL isMinimized;
@property (nonatomic, assign) BOOL isFullscreen;
@property (nonatomic, assign) CGRect frame;
@end

@implementation WinTabAXMeta
@end

// Per-PID resilient AX cache:
// - Timeouts never wipe existing cache entries.
// - Empty kAXWindowsAttribute on inactive Spaces preserves live off-Space windows!
static os_unfair_lock g_ax_cache_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSNumber *, NSDictionary<NSNumber *, WinTabAXMeta *> *> *g_ax_by_pid = nil;
static NSMutableDictionary<NSNumber *, NSValue *> *g_observers = nil; // pid -> AXObserverRef
static dispatch_queue_t g_ax_queue = NULL;
static uint32_t g_last_focused_wid = 0;
static pid_t    g_last_focused_pid = 0;

// Cross-Space / Fullscreen focus settle tracking (main thread only)
static uint64_t g_focus_gen = 0;
static uint32_t g_pending_focus_wid = 0;
static pid_t    g_pending_focus_pid = 0;
static BOOL     g_pending_focus_active = NO;

static inline NSString *ax_copy_string(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) == kAXErrorSuccess && val != NULL) {
        if (CFGetTypeID(val) == CFStringGetTypeID()) {
            return CFBridgingRelease(val);
        }
        CFRelease(val);
    }
    return nil;
}

static inline BOOL ax_copy_bool(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    BOOL result = NO;
    if (AXUIElementCopyAttributeValue(el, attr, &val) == kAXErrorSuccess && val != NULL) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
            result = CFBooleanGetValue((CFBooleanRef)val);
        }
        CFRelease(val);
    }
    return result;
}

static inline CGRect ax_copy_frame(AXUIElementRef el) {
    CGPoint origin = CGPointZero;
    CGSize size = CGSizeZero;
    CFTypeRef posVal = NULL;
    CFTypeRef sizeVal = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &posVal) == kAXErrorSuccess && posVal) {
        AXValueGetValue((AXValueRef)posVal, kAXValueCGPointType, &origin);
        CFRelease(posVal);
    }
    if (AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &sizeVal) == kAXErrorSuccess && sizeVal) {
        AXValueGetValue((AXValueRef)sizeVal, kAXValueCGSizeType, &size);
        CFRelease(sizeVal);
    }
    return CGRectMake(origin.x, origin.y, size.width, size.height);
}

static uint32_t ax_window_id(AXUIElementRef win) {
    if (!fn_AXUIElementGetWindow || !win) return 0;
    CGWindowID wid = 0;
    if (fn_AXUIElementGetWindow(win, &wid) == kAXErrorSuccess) {
        return wid;
    }
    return 0;
}

static BOOL is_real_ax_window(AXUIElementRef winEl, BOOL isMinimized, CGRect frame) {
    NSString *role = ax_copy_string(winEl, kAXRoleAttribute);
    if (role.length > 0 && ![role isEqualToString:@"AXWindow"]) {
        return NO;
    }

    NSString *subrole = ax_copy_string(winEl, kAXSubroleAttribute);
    if (subrole.length > 0) {
        if (![subrole isEqualToString:@"AXStandardWindow"] &&
            ![subrole isEqualToString:@"AXDialog"]) {
            return NO;
        }
    }

    if (!isMinimized && (frame.size.width < 100.0 || frame.size.height < 80.0)) {
        return NO;
    }
    return YES;
}

static void record_ax_window_if_valid(AXUIElementRef winEl,
                                      pid_t pid,
                                      NSMutableDictionary<NSNumber *, WinTabAXMeta *> *outDict) {
    if (!winEl) return;
    uint32_t wid = ax_window_id(winEl);
    if (wid == 0 || outDict[@(wid)] != nil) return;

    BOOL isMin = ax_copy_bool(winEl, kAXMinimizedAttribute);
    CGRect frame = ax_copy_frame(winEl);
    if (!is_real_ax_window(winEl, isMin, frame)) {
        return;
    }

    WinTabAXMeta *meta = [WinTabAXMeta new];
    meta.windowId = wid;
    meta.pid = pid;
    meta.title = ax_copy_string(winEl, kAXTitleAttribute) ?: @"";
    meta.isMinimized = isMin;
    meta.isFullscreen = ax_copy_bool(winEl, CFSTR("AXFullScreen"));
    meta.frame = frame;
    outDict[@(wid)] = meta;
}

uint32_t wintab_window_ops_focused_window_id(pid_t pid) {
    resolve_private_symbols();
    if (pid <= 0 || !AXIsProcessTrusted()) return 0;

    AXUIElementRef appEl = AXUIElementCreateApplication(pid);
    if (!appEl) return 0;
    AXUIElementSetMessagingTimeout(appEl, 0.15f);

    uint32_t wid = 0;
    CFTypeRef winRef = NULL;
    if (AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute, &winRef) == kAXErrorSuccess && winRef) {
        wid = ax_window_id((AXUIElementRef)winRef);
        CFRelease(winRef);
    }
    if (wid == 0) {
        if (AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute, &winRef) == kAXErrorSuccess && winRef) {
            wid = ax_window_id((AXUIElementRef)winRef);
            CFRelease(winRef);
        }
    }
    CFRelease(appEl);
    return wid;
}

static NSSet<NSNumber *> *current_live_cg_window_ids(void) {
    CFArrayRef cgListRef = CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    NSArray<NSDictionary *> *cgList = cgListRef ? CFBridgingRelease(cgListRef) : @[];
    NSMutableSet<NSNumber *> *ids = [NSMutableSet setWithCapacity:cgList.count];
    for (NSDictionary *d in cgList) {
        if ([d[(id)kCGWindowLayer] intValue] != 0) continue;
        NSNumber *wid = d[(id)kCGWindowNumber];
        if (wid) [ids addObject:wid];
    }
    return ids;
}

static void refresh_ax_cache_for_pid(pid_t pid, NSSet<NSNumber *> * _Nullable liveCgWids) {
    if (!AXIsProcessTrusted() || pid <= 0 || pid == getpid()) return;

    AXUIElementRef appEl = AXUIElementCreateApplication(pid);
    if (!appEl) return;
    AXUIElementSetMessagingTimeout(appEl, 0.25f);

    NSMutableDictionary<NSNumber *, WinTabAXMeta *> *appWins = [NSMutableDictionary dictionary];
    BOOL axResponded = NO;

    CFTypeRef windowsVal = NULL;
    AXError err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute, &windowsVal);
    if (err == kAXErrorSuccess && windowsVal) {
        axResponded = YES;
        if (CFGetTypeID(windowsVal) == CFArrayGetTypeID()) {
            NSArray *axWins = (__bridge NSArray *)windowsVal;
            for (id item in axWins) {
                record_ax_window_if_valid((__bridge AXUIElementRef)item, pid, appWins);
            }
        }
        CFRelease(windowsVal);
    }

    // Fallback for fullscreen / SDL / Metal apps (e.g., native fullscreen games) where
    // kAXWindowsAttribute returns empty on inactive Spaces or fullscreen, while
    // kAXFocusedWindowAttribute / kAXMainWindowAttribute still return the real window!
    CFTypeRef focRef = NULL;
    if (AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute, &focRef) == kAXErrorSuccess && focRef) {
        axResponded = YES;
        record_ax_window_if_valid((AXUIElementRef)focRef, pid, appWins);
        CFRelease(focRef);
    }
    CFTypeRef mainRef = NULL;
    if (AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute, &mainRef) == kAXErrorSuccess && mainRef) {
        axResponded = YES;
        record_ax_window_if_valid((AXUIElementRef)mainRef, pid, appWins);
        CFRelease(mainRef);
    }

    CFRelease(appEl);

    if (!axResponded) {
        return; // App timed out — keep previous stable cache untouched.
    }

    // Preserve previously cached AX entries whose windows are still alive in WindowServer
    // (e.g., windows sitting on an inactive Space that macOS temporarily omits from kAXWindowsAttribute!).
    os_unfair_lock_lock(&g_ax_cache_lock);
    NSDictionary<NSNumber *, WinTabAXMeta *> *prevMap = g_ax_by_pid[@(pid)];
    if (prevMap.count > 0 && liveCgWids != nil) {
        for (NSNumber *widKey in prevMap) {
            if (appWins[widKey] == nil && [liveCgWids containsObject:widKey]) {
                appWins[widKey] = prevMap[widKey];
            }
        }
    }

    // Never store a deceptive empty @{} dictionary for an app — removing the key allows
    // CGWindowList fallback to keep real on-screen/fullscreen windows visible!
    if (appWins.count > 0) {
        g_ax_by_pid[@(pid)] = appWins;
    } else {
        [g_ax_by_pid removeObjectForKey:@(pid)];
    }
    os_unfair_lock_unlock(&g_ax_cache_lock);
}

static void refresh_ax_cache_all_blocking(void) {
    if (!AXIsProcessTrusted()) return;

    pid_t selfPid = getpid();
    NSSet<NSNumber *> *liveCgWids = current_live_cg_window_ids();
    NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
    NSMutableSet<NSNumber *> *alivePids = [NSMutableSet set];

    for (NSRunningApplication *app in apps) {
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        pid_t pid = app.processIdentifier;
        if (pid <= 0 || pid == selfPid) continue;
        [alivePids addObject:@(pid)];
        refresh_ax_cache_for_pid(pid, liveCgWids);
    }

    os_unfair_lock_lock(&g_ax_cache_lock);
    NSArray<NSNumber *> *cachedPids = [g_ax_by_pid allKeys];
    for (NSNumber *p in cachedPids) {
        if (![alivePids containsObject:p]) {
            [g_ax_by_pid removeObjectForKey:p];
        }
    }
    os_unfair_lock_unlock(&g_ax_cache_lock);
}

static void ax_observer_callback(AXObserverRef observer,
                                 AXUIElementRef element,
                                 CFStringRef notification,
                                 void *refcon) {
    pid_t pid = (pid_t)(intptr_t)refcon;
    if (CFEqual(notification, kAXFocusedWindowChangedNotification) ||
        CFEqual(notification, kAXMainWindowChangedNotification)) {
        uint32_t wid = ax_window_id(element);
        if (wid == 0) {
            wid = wintab_window_ops_focused_window_id(pid);
        }
        if (wid != 0) {
            NSString *title = ax_copy_string(element, kAXTitleAttribute);
            os_unfair_lock_lock(&g_ax_cache_lock);
            g_last_focused_wid = wid;
            g_last_focused_pid = pid;
            NSDictionary<NSNumber *, WinTabAXMeta *> *pidMap = g_ax_by_pid[@(pid)];
            WinTabAXMeta *meta = pidMap[@(wid)];
            if (meta && title.length > 0) {
                meta.title = title;
            }
            os_unfair_lock_unlock(&g_ax_cache_lock);

            dispatch_async(dispatch_get_main_queue(), ^{
                wintab_rust_on_window_focused(wid, pid);
            });
        }
    } else if (CFEqual(notification, kAXTitleChangedNotification)) {
        uint32_t wid = ax_window_id(element);
        NSString *title = ax_copy_string(element, kAXTitleAttribute);
        if (wid != 0 && title != nil) {
            os_unfair_lock_lock(&g_ax_cache_lock);
            WinTabAXMeta *meta = g_ax_by_pid[@(pid)][@(wid)];
            if (meta) {
                meta.title = title;
            }
            os_unfair_lock_unlock(&g_ax_cache_lock);
        }
    } else if (CFEqual(notification, kAXWindowCreatedNotification) ||
               CFEqual(notification, kAXUIElementDestroyedNotification)) {
        if (g_ax_queue) {
            dispatch_async(g_ax_queue, ^{
                @autoreleasepool {
                    NSSet<NSNumber *> *live = current_live_cg_window_ids();
                    refresh_ax_cache_for_pid(pid, live);
                }
            });
        }
    }
}

void wintab_window_ops_refresh_observers(void) {
    resolve_private_symbols();
    if (!AXIsProcessTrusted()) return;

    pid_t selfPid = getpid();
    NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
    NSMutableSet<NSNumber *> *alivePids = [NSMutableSet set];

    for (NSRunningApplication *app in apps) {
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        pid_t pid = app.processIdentifier;
        if (pid <= 0 || pid == selfPid) continue;
        [alivePids addObject:@(pid)];

        if (g_observers[@(pid)] != nil) continue;

        AXObserverRef observer = NULL;
        if (AXObserverCreate(pid, ax_observer_callback, &observer) != kAXErrorSuccess || !observer) {
            continue;
        }
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        if (appEl) {
            void *refcon = (void *)(intptr_t)pid;
            AXObserverAddNotification(observer, appEl, kAXFocusedWindowChangedNotification, refcon);
            AXObserverAddNotification(observer, appEl, kAXMainWindowChangedNotification, refcon);
            AXObserverAddNotification(observer, appEl, kAXTitleChangedNotification, refcon);
            AXObserverAddNotification(observer, appEl, kAXWindowCreatedNotification, refcon);
            AXObserverAddNotification(observer, appEl, kAXUIElementDestroyedNotification, refcon);
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopCommonModes);
            g_observers[@(pid)] = [NSValue valueWithPointer:observer];
            CFRelease(appEl);
        } else {
            CFRelease(observer);
        }
    }

    NSArray<NSNumber *> *tracked = [g_observers allKeys];
    for (NSNumber *pidKey in tracked) {
        if (![alivePids containsObject:pidKey]) {
            AXObserverRef obs = (AXObserverRef)[g_observers[pidKey] pointerValue];
            if (obs) {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), kCFRunLoopCommonModes);
                CFRelease(obs);
            }
            [g_observers removeObjectForKey:pidKey];
        }
    }
}

void wintab_window_ops_init(void) {
    resolve_private_symbols();
    g_ax_by_pid = [NSMutableDictionary dictionary];
    g_observers = [NSMutableDictionary dictionary];
    g_ax_queue = dispatch_queue_create("com.wintab.ax_scan", DISPATCH_QUEUE_SERIAL);
    wintab_window_ops_refresh_observers();
}

static NSSet<NSNumber *> *all_active_space_ids(CGSConnectionID cid, uint64_t *outPrimarySpace) {
    NSMutableSet<NSNumber *> *active = [NSMutableSet set];
    uint64_t primary = (cid && fn_SLSGetActiveSpace) ? fn_SLSGetActiveSpace(cid) : 0;
    if (primary != 0) {
        [active addObject:@(primary)];
    }

    if (cid && fn_SLSCopyManagedDisplaySpaces) {
        CFArrayRef dispArrRef = fn_SLSCopyManagedDisplaySpaces(cid);
        if (dispArrRef) {
            NSArray *displays = CFBridgingRelease(dispArrRef);
            for (NSDictionary *disp in displays) {
                NSDictionary *cur = disp[@"Current Space"];
                NSNumber *sid = cur[@"ManagedSpaceID"] ?: cur[@"id64"];
                if (sid && sid.unsignedLongLongValue != 0) {
                    [active addObject:sid];
                    if (primary == 0) primary = sid.unsignedLongLongValue;
                }
            }
        }
    }
    if (outPrimarySpace) *outPrimarySpace = primary;
    return active;
}

static BOOL is_fullscreen_space(CGSConnectionID cid, uint64_t spaceId) {
    if (!fn_SLSSpaceGetType || cid == 0 || spaceId == 0) return NO;
    return fn_SLSSpaceGetType(cid, spaceId) == kCGSSpaceTypeFullscreen;
}

static BOOL any_active_space_is_fullscreen(CGSConnectionID cid, NSSet<NSNumber *> *activeSpaces) {
    for (NSNumber *s in activeSpaces) {
        if (is_fullscreen_space(cid, s.unsignedLongLongValue)) {
            return YES;
        }
    }
    return NO;
}

static uint64_t inspect_window_spaces(CGSConnectionID cid,
                                      uint32_t wid,
                                      NSSet<NSNumber *> *activeSpaces,
                                      BOOL *outHasAnySpace,
                                      BOOL *outOnCurrentSpace) {
    if (!fn_SLSCopySpacesForWindows || cid == 0) {
        *outHasAnySpace = YES;
        *outOnCurrentSpace = YES;
        return 0;
    }
    NSArray *arr = @[@(wid)];
    CFArrayRef spacesRef = fn_SLSCopySpacesForWindows(cid, 0x7, (__bridge CFArrayRef)arr);
    if (!spacesRef) {
        *outHasAnySpace = NO;
        *outOnCurrentSpace = NO;
        return 0;
    }
    NSArray<NSNumber *> *spaces = CFBridgingRelease(spacesRef);
    if (spaces.count == 0) {
        *outHasAnySpace = NO;
        *outOnCurrentSpace = NO;
        return 0;
    }
    *outHasAnySpace = YES;
    for (NSNumber *s in spaces) {
        if ([activeSpaces containsObject:s]) {
            *outOnCurrentSpace = YES;
            return s.unsignedLongLongValue;
        }
    }
    *outOnCurrentSpace = NO;
    return spaces[0].unsignedLongLongValue;
}

static void publish_window_snapshot_now(BOOL allow_ax_focus_query) {
    resolve_private_symbols();

    pid_t selfPid = getpid();
    CGSConnectionID cid = fn_SLSMainConnectionID ? fn_SLSMainConnectionID() : 0;
    uint64_t primarySpace = 0;
    NSSet<NSNumber *> *activeSpaces = all_active_space_ids(cid, &primarySpace);

    NSMutableDictionary<NSNumber *, NSRunningApplication *> *regularApps = [NSMutableDictionary dictionary];
    NSRunningApplication *frontApp = [[NSWorkspace sharedWorkspace] frontmostApplication];
    pid_t frontPid = (frontApp && frontApp.processIdentifier != selfPid) ? frontApp.processIdentifier : 0;

    uint32_t cachedFrontWid = 0;
    NSMutableDictionary<NSNumber *, NSDictionary<NSNumber *, WinTabAXMeta *> *> *axByPidCopy = nil;
    os_unfair_lock_lock(&g_ax_cache_lock);
    if (g_last_focused_pid == frontPid) {
        cachedFrontWid = g_last_focused_wid;
    }
    axByPidCopy = [NSMutableDictionary dictionaryWithCapacity:g_ax_by_pid.count];
    for (NSNumber *p in g_ax_by_pid) {
        axByPidCopy[p] = [g_ax_by_pid[p] copy];
    }
    os_unfair_lock_unlock(&g_ax_cache_lock);

    uint32_t frontFocusedWid = cachedFrontWid;
    if (allow_ax_focus_query && frontPid > 0) {
        uint32_t queried = wintab_window_ops_focused_window_id(frontPid);
        if (queried != 0) {
            frontFocusedWid = queried;
            os_unfair_lock_lock(&g_ax_cache_lock);
            g_last_focused_wid = queried;
            g_last_focused_pid = frontPid;
            os_unfair_lock_unlock(&g_ax_cache_lock);
        }
    }

    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        if (app.activationPolicy == NSApplicationActivationPolicyRegular && app.processIdentifier != selfPid) {
            regularApps[@(app.processIdentifier)] = app;
        }
    }

    BOOL axTrusted = AXIsProcessTrusted();

    CFArrayRef cgListRef = CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    NSArray<NSDictionary *> *cgList = cgListRef ? CFBridgingRelease(cgListRef) : @[];

    // Pre-check whether the frontmost app has ANY on-screen window that matched its AX cache.
    // If not (e.g., native fullscreen game whose AX wasn't refreshed yet), we must NEVER drop its main window!
    BOOL frontHasAxMatchOnScreen = NO;
    NSDictionary<NSNumber *, WinTabAXMeta *> *frontAxMap = (frontPid > 0) ? axByPidCopy[@(frontPid)] : nil;
    if (frontPid > 0 && frontAxMap.count > 0) {
        for (NSDictionary *dict in cgList) {
            if ([dict[(id)kCGWindowLayer] intValue] != 0) continue;
            if ([dict[(id)kCGWindowOwnerPID] intValue] != frontPid) continue;
            if (![dict[(id)kCGWindowIsOnscreen] boolValue]) continue;
            NSNumber *widNum = dict[(id)kCGWindowNumber];
            if (widNum && frontAxMap[widNum] != nil) {
                frontHasAxMatchOnScreen = YES;
                break;
            }
        }
    }

    __attribute__((objc_precise_lifetime))
    NSMutableArray<NSDictionary *> *merged = [NSMutableArray arrayWithCapacity:32];
    NSMutableSet<NSNumber *> *seenWids = [NSMutableSet set];
    int32_t z = 0;
    BOOL assignedFrontFallback = NO;

    for (NSDictionary *dict in cgList) {
        NSNumber *layerNum = dict[(id)kCGWindowLayer];
        if (!layerNum || layerNum.intValue != 0) continue;

        double alpha = [dict[(id)kCGWindowAlpha] doubleValue];
        if (alpha <= 0.01) continue;

        NSNumber *pidNum = dict[(id)kCGWindowOwnerPID];
        NSNumber *widNum = dict[(id)kCGWindowNumber];
        if (!pidNum || !widNum) continue;

        pid_t pid = pidNum.intValue;
        uint32_t wid = widNum.unsignedIntValue;
        if (pid == selfPid || wid == 0) continue;

        NSRunningApplication *app = regularApps[@(pid)];
        if (!app) continue;

        CGRect bounds = CGRectZero;
        CFDictionaryRef boundsDict = (__bridge CFDictionaryRef)dict[(id)kCGWindowBounds];
        if (boundsDict) {
            CGRectMakeWithDictionaryRepresentation(boundsDict, &bounds);
        }

        NSDictionary<NSNumber *, WinTabAXMeta *> *pidAxMap = axByPidCopy[@(pid)];
        WinTabAXMeta *ax = pidAxMap[@(wid)];
        BOOL isOnScreen = [dict[(id)kCGWindowIsOnscreen] boolValue];
        BOOL isMinimized = ax ? ax.isMinimized : NO;
        BOOL isHidden = app.isHidden;

        BOOL hasAnySpace = YES;
        BOOL onCurrentSpace = isOnScreen;
        uint64_t spaceId = primarySpace;
        if (!isOnScreen || (pid == frontPid && ax == nil)) {
            spaceId = inspect_window_spaces(cid, wid, activeSpaces, &hasAnySpace, &onCurrentSpace);
            if (isOnScreen) {
                onCurrentSpace = YES;
                hasAnySpace = YES;
            }
        }

        BOOL inFullscreenSpace = is_fullscreen_space(cid, spaceId);
        BOOL isFullscreen = (ax && ax.isFullscreen) || inFullscreenSpace;

        // Strict deterministic ghost elimination (while NEVER dropping native fullscreen or focused windows!):
        // 1. Off-screen helper windows belonging to NO Space (e.g. internal 500x500 backing windows)
        //    and not minimized/hidden/AX -> reject!
        if (!isOnScreen && !hasAnySpace && !isMinimized && !isHidden && ax == nil) {
            continue;
        }

        // 2. When AX has a NON-EMPTY verified window list for this app, filter transient popups
        //    (e.g. Chrome omnibox dropdowns), EXCEPT never filter out:
        //    - the explicitly focused window (wid == frontFocusedWid),
        //    - any native Fullscreen Space main window (type == 4),
        //    - the frontmost app's large on-screen main window if none of its AX entries matched on-screen,
        //    - real windows on OTHER Spaces.
        if (axTrusted && pidAxMap.count > 0) {
            if (ax == nil) {
                BOOL isExplicitlyFocused = (frontFocusedWid != 0 && wid == frontFocusedWid);
                BOOL isLargeMainBounds = (bounds.size.width >= 200.0 && bounds.size.height >= 150.0);
                BOOL isFrontMainFallback = (pid == frontPid && isOnScreen && !frontHasAxMatchOnScreen && isLargeMainBounds);
                BOOL isFullscreenMain = (inFullscreenSpace && isLargeMainBounds);
                BOOL validOtherSpaceWindow = (!onCurrentSpace && hasAnySpace && !isMinimized &&
                                              bounds.size.width >= 150.0 && bounds.size.height >= 100.0);
                if (!isExplicitlyFocused && !isFrontMainFallback && !isFullscreenMain && !validOtherSpaceWindow) {
                    continue;
                }
            }
        } else {
            // AX not granted or app has no cached AX entries (e.g., newly launched or fullscreen SDL app):
            // accept real visible windows and real other-Space windows.
            if (!isOnScreen && (!hasAnySpace || onCurrentSpace)) {
                continue;
            }
            if (!isMinimized && (bounds.size.width < 120.0 || bounds.size.height < 80.0)) {
                continue;
            }
        }

        NSString *cgName = dict[(id)kCGWindowName];
        NSString *title = (ax && ax.title.length > 0) ? ax.title : (cgName ?: @"");
        NSString *appName = app.localizedName ?: (dict[(id)kCGWindowOwnerName] ?: @"");
        NSString *bundleId = app.bundleIdentifier ?: @"";

        BOOL isFocused = NO;
        if (frontFocusedWid != 0) {
            isFocused = (wid == frontFocusedWid);
        } else if (pid == frontPid && isOnScreen && !assignedFrontFallback) {
            isFocused = YES;
            assignedFrontFallback = YES;
        }

        [seenWids addObject:@(wid)];
        [merged addObject:@{
            @"wid": @(wid),
            @"pid": @(pid),
            @"z": @(z++),
            @"space": @(spaceId),
            @"x": @((int32_t)bounds.origin.x),
            @"y": @((int32_t)bounds.origin.y),
            @"w": @((int32_t)bounds.size.width),
            @"h": @((int32_t)bounds.size.height),
            @"min": @(isMinimized),
            @"hid": @(isHidden),
            @"fs": @(isFullscreen),
            @"cur": @(onCurrentSpace),
            @"foc": @(isFocused),
            @"app": appName,
            @"title": title,
            @"bundle": bundleId,
        }];
    }

    // 2. Include AX-verified windows missed by CGWindowList (e.g., minimized to Dock or hidden app windows).
    for (NSNumber *pidKey in axByPidCopy) {
        NSRunningApplication *app = regularApps[pidKey];
        if (!app) continue;
        NSDictionary<NSNumber *, WinTabAXMeta *> *pidWins = axByPidCopy[pidKey];
        for (NSNumber *widKey in pidWins) {
            if ([seenWids containsObject:widKey]) continue;
            WinTabAXMeta *ax = pidWins[widKey];
            if (!ax.isMinimized && !app.isHidden &&
                (ax.frame.size.width < 100.0 || ax.frame.size.height < 80.0)) {
                continue;
            }

            BOOL hasAnySpace = NO;
            BOOL onCurrentSpace = NO;
            uint64_t spaceId = inspect_window_spaces(cid, ax.windowId, activeSpaces, &hasAnySpace, &onCurrentSpace);
            if (!hasAnySpace && !ax.isMinimized && !app.isHidden) {
                continue;
            }
            BOOL isFocused = (frontFocusedWid != 0 && ax.windowId == frontFocusedWid);

            [seenWids addObject:widKey];
            [merged addObject:@{
                @"wid": @(ax.windowId),
                @"pid": @(ax.pid),
                @"z": @(z++),
                @"space": @(spaceId),
                @"x": @((int32_t)ax.frame.origin.x),
                @"y": @((int32_t)ax.frame.origin.y),
                @"w": @((int32_t)ax.frame.size.width),
                @"h": @((int32_t)ax.frame.size.height),
                @"min": @(ax.isMinimized),
                @"hid": @(app.isHidden),
                @"fs": @(ax.isFullscreen),
                @"cur": @(onCurrentSpace || ax.isMinimized),
                @"foc": @(isFocused),
                @"app": app.localizedName ?: @"",
                @"title": ax.title ?: @"",
                @"bundle": app.bundleIdentifier ?: @"",
            }];
        }
    }

    NSUInteger count = merged.count;
    WinTabNativeWindow *cItems = count > 0 ? calloc(count, sizeof(WinTabNativeWindow)) : NULL;
    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary *d = merged[i];
        cItems[i].window_id = [d[@"wid"] unsignedIntValue];
        cItems[i].pid = [d[@"pid"] intValue];
        cItems[i].z_order = [d[@"z"] intValue];
        cItems[i].space_id = [d[@"space"] unsignedLongLongValue];
        cItems[i].x = [d[@"x"] intValue];
        cItems[i].y = [d[@"y"] intValue];
        cItems[i].width = [d[@"w"] intValue];
        cItems[i].height = [d[@"h"] intValue];
        cItems[i].is_minimized = [d[@"min"] boolValue] ? 1 : 0;
        cItems[i].is_hidden = [d[@"hid"] boolValue] ? 1 : 0;
        cItems[i].is_fullscreen = [d[@"fs"] boolValue] ? 1 : 0;
        cItems[i].is_on_current_space = [d[@"cur"] boolValue] ? 1 : 0;
        cItems[i].is_focused = [d[@"foc"] boolValue] ? 1 : 0;
        cItems[i].app_name = [(NSString *)d[@"app"] UTF8String];
        cItems[i].window_title = [(NSString *)d[@"title"] UTF8String];
        cItems[i].bundle_id = [(NSString *)d[@"bundle"] UTF8String];
    }

    wintab_rust_on_windows_snapshot(cItems, count, primarySpace, frontPid);
    free(cItems);
}

void wintab_window_ops_enumerate(BOOL sync_fast) {
    if (sync_fast) {
        publish_window_snapshot_now(NO);
        if (g_ax_queue) {
            dispatch_async(g_ax_queue, ^{
                @autoreleasepool {
                    refresh_ax_cache_all_blocking();
                }
            });
        }
    } else {
        if (!g_ax_queue) {
            refresh_ax_cache_all_blocking();
            publish_window_snapshot_now(YES);
            return;
        }
        dispatch_async(g_ax_queue, ^{
            @autoreleasepool {
                refresh_ax_cache_all_blocking();
                dispatch_async(dispatch_get_main_queue(), ^{
                    publish_window_snapshot_now(YES);
                });
            }
        });
    }
}

void wintab_macos_request_windows_refresh(int32_t sync_fast) {
    wintab_window_ops_enumerate(sync_fast != 0);
}

static AXUIElementRef find_ax_window(pid_t pid, uint32_t targetWid) {
    if (!AXIsProcessTrusted() || pid <= 0) return NULL;
    AXUIElementRef appEl = AXUIElementCreateApplication(pid);
    if (!appEl) return NULL;
    AXUIElementSetMessagingTimeout(appEl, 0.25f);

    AXUIElementRef found = NULL;
    CFTypeRef windowsVal = NULL;
    if (AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute, &windowsVal) == kAXErrorSuccess && windowsVal) {
        if (CFGetTypeID(windowsVal) == CFArrayGetTypeID()) {
            NSArray *wins = (__bridge NSArray *)windowsVal;
            for (id item in wins) {
                AXUIElementRef w = (__bridge AXUIElementRef)item;
                if (ax_window_id(w) == targetWid) {
                    CFRetain(w);
                    found = w;
                    break;
                }
            }
        }
        CFRelease(windowsVal);
    }

    // Fallback to FocusedWindow / MainWindow when kAXWindowsAttribute is empty (SDL/fullscreen apps).
    if (!found) {
        CFTypeRef ref = NULL;
        if (AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute, &ref) == kAXErrorSuccess && ref) {
            if (ax_window_id((AXUIElementRef)ref) == targetWid) {
                found = (AXUIElementRef)ref; // transfers ownership
            } else {
                CFRelease(ref);
            }
        }
    }
    if (!found) {
        CFTypeRef ref = NULL;
        if (AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute, &ref) == kAXErrorSuccess && ref) {
            if (ax_window_id((AXUIElementRef)ref) == targetWid) {
                found = (AXUIElementRef)ref; // transfers ownership
            } else {
                CFRelease(ref);
            }
        }
    }

    CFRelease(appEl);
    return found;
}

static void make_key_window_skylight(const ProcessSerialNumber *psn, uint32_t wid) {
    if (!fn_SLPSPostEventRecordTo || !psn) return;
    uint8_t bytes1[0xf8];
    memset(bytes1, 0, sizeof(bytes1));
    bytes1[0x04] = 0xf8;
    bytes1[0x08] = 0x01;
    bytes1[0x3a] = 0x10;
    memcpy(bytes1 + 0x3c, &wid, sizeof(uint32_t));
    memset(bytes1 + 0x20, 0xff, 0x10);
    fn_SLPSPostEventRecordTo(psn, bytes1);

    uint8_t bytes2[0xf8];
    memset(bytes2, 0, sizeof(bytes2));
    bytes2[0x04] = 0xf8;
    bytes2[0x08] = 0x02;
    bytes2[0x3a] = 0x10;
    memcpy(bytes2 + 0x3c, &wid, sizeof(uint32_t));
    memset(bytes2 + 0x20, 0xff, 0x10);
    fn_SLPSPostEventRecordTo(psn, bytes2);
}

static void activate_and_raise_window_once(uint32_t window_id, pid_t pid, BOOL force_activate) {
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!app) return;

    if (app.isHidden) {
        [app unhide];
    }

    AXUIElementRef axWin = find_ax_window(pid, window_id);
    if (axWin && ax_copy_bool(axWin, kAXMinimizedAttribute)) {
        AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute, kCFBooleanFalse);
    }

    ProcessSerialNumber psn = {0, 0};
    BOOL hasPsn = (fn_GetProcessForPID && fn_GetProcessForPID(pid, &psn) == noErr);
    BOOL skylightOk = NO;
    if (hasPsn && fn_SLPSSetFrontProcessWithOptions) {
        CGError err = fn_SLPSSetFrontProcessWithOptions(&psn, window_id, 0x200);
        make_key_window_skylight(&psn, window_id);
        skylightOk = (err == kCGErrorSuccess);
    }

    if (force_activate || !skylightOk || !app.isActive) {
        if (@available(macOS 14.0, *)) {
            [NSApp yieldActivationToApplication:app];
        }
        [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
    }

    if (axWin) {
        AXUIElementSetAttributeValue(axWin, kAXMainAttribute, kCFBooleanTrue);
        AXUIElementPerformAction(axWin, kAXRaiseAction);
        CFRelease(axWin);
    }
    if (hasPsn) {
        make_key_window_skylight(&psn, window_id);
    }
}

static void settle_pending_cross_space_focus(uint64_t expected_gen, BOOL force_retry_activate) {
    if (!g_pending_focus_active || expected_gen != g_focus_gen) return;
    uint32_t wid = g_pending_focus_wid;
    pid_t pid = g_pending_focus_pid;
    if (wid == 0 || pid <= 0) return;

    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!app) {
        g_pending_focus_active = NO;
        return;
    }

    BOOL needActivate = force_retry_activate || !app.isActive;
    activate_and_raise_window_once(wid, pid, needActivate);
}

void wintab_window_ops_on_space_changed(void) {
    // Called the instant macOS finishes switching Spaces (e.g., exiting a native Fullscreen Space).
    // Re-query AX on the destination Space and raise/key the exact target window!
    if (g_pending_focus_active) {
        uint64_t gen = g_focus_gen;
        settle_pending_cross_space_focus(gen, NO);
    }
}

void wintab_macos_focus_window(uint32_t window_id, int32_t pid) {
    resolve_private_symbols();

    CGSConnectionID cid = fn_SLSMainConnectionID ? fn_SLSMainConnectionID() : 0;
    uint64_t primarySpace = 0;
    NSSet<NSNumber *> *activeSpaces = all_active_space_ids(cid, &primarySpace);

    BOOL hasAnySpace = NO;
    BOOL targetOnCurrentSpace = YES;
    inspect_window_spaces(cid, window_id, activeSpaces, &hasAnySpace, &targetOnCurrentSpace);
    BOOL leavingFullscreen = any_active_space_is_fullscreen(cid, activeSpaces);
    BOOL isCrossSpace = !targetOnCurrentSpace || leavingFullscreen;

    os_unfair_lock_lock(&g_ax_cache_lock);
    g_last_focused_wid = window_id;
    g_last_focused_pid = pid;
    os_unfair_lock_unlock(&g_ax_cache_lock);

    g_focus_gen++;
    uint64_t gen = g_focus_gen;
    g_pending_focus_wid = window_id;
    g_pending_focus_pid = pid;
    g_pending_focus_active = isCrossSpace;

    // Immediate activation + SkyLight exact-window focus (initiates Space transition if cross-Space).
    activate_and_raise_window_once(window_id, pid, isCrossSpace);

    if (isCrossSpace) {
        // Fallback settle hooks for async Fullscreen -> Desktop Space transitions:
        // Once macOS arrives on the target Space, find_ax_window() can see the target window and raise it!
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.14 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            settle_pending_cross_space_focus(gen, YES);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.32 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            settle_pending_cross_space_focus(gen, NO);
            if (gen == g_focus_gen) {
                g_pending_focus_active = NO;
            }
        });
    }

    // MRU truth reconciliation: if macOS refused to switch focus (e.g., modal sheet or exclusive lock),
    // resync our local & Rust MRU back to the true frontmost window so subsequent Cmd+Tab never drifts!
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.42 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gen != g_focus_gen) return;
        NSRunningApplication *actualFront = [[NSWorkspace sharedWorkspace] frontmostApplication];
        if (!actualFront || actualFront.processIdentifier == getpid()) return;
        pid_t realPid = actualFront.processIdentifier;
        if (realPid != pid) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                uint32_t realWid = wintab_window_ops_focused_window_id(realPid);
                if (realWid != 0) {
                    os_unfair_lock_lock(&g_ax_cache_lock);
                    g_last_focused_wid = realWid;
                    g_last_focused_pid = realPid;
                    os_unfair_lock_unlock(&g_ax_cache_lock);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (gen == g_focus_gen) {
                            wintab_rust_on_window_focused(realWid, realPid);
                        }
                    });
                }
            });
        }
    });
}

void wintab_macos_close_window(uint32_t window_id, int32_t pid) {
    resolve_private_symbols();
    AXUIElementRef axWin = find_ax_window(pid, window_id);
    if (!axWin) return;

    CFTypeRef closeBtn = NULL;
    if (AXUIElementCopyAttributeValue(axWin, kAXCloseButtonAttribute, &closeBtn) == kAXErrorSuccess && closeBtn) {
        AXUIElementPerformAction((AXUIElementRef)closeBtn, kAXPressAction);
        CFRelease(closeBtn);
    }
    CFRelease(axWin);
}

void wintab_macos_minimize_toggle(uint32_t window_id, int32_t pid) {
    resolve_private_symbols();
    AXUIElementRef axWin = find_ax_window(pid, window_id);
    if (!axWin) return;

    BOOL isMin = ax_copy_bool(axWin, kAXMinimizedAttribute);
    AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute, isMin ? kCFBooleanFalse : kCFBooleanTrue);
    CFRelease(axWin);
}

void wintab_macos_fullscreen_toggle(uint32_t window_id, int32_t pid) {
    resolve_private_symbols();
    AXUIElementRef axWin = find_ax_window(pid, window_id);
    if (!axWin) return;

    BOOL isFs = ax_copy_bool(axWin, CFSTR("AXFullScreen"));
    AXError err = AXUIElementSetAttributeValue(axWin, CFSTR("AXFullScreen"), isFs ? kCFBooleanFalse : kCFBooleanTrue);
    if (err != kAXErrorSuccess) {
        CFTypeRef fsBtn = NULL;
        if (AXUIElementCopyAttributeValue(axWin, CFSTR("AXFullScreenButton"), &fsBtn) == kAXErrorSuccess && fsBtn) {
            AXUIElementPerformAction((AXUIElementRef)fsBtn, kAXPressAction);
            CFRelease(fsBtn);
        } else if (AXUIElementCopyAttributeValue(axWin, kAXZoomButtonAttribute, &fsBtn) == kAXErrorSuccess && fsBtn) {
            AXUIElementPerformAction((AXUIElementRef)fsBtn, kAXPressAction);
            CFRelease(fsBtn);
        }
    }
    CFRelease(axWin);
}

void wintab_macos_hide_app_toggle(int32_t pid) {
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!app) return;
    if (app.isHidden) {
        [app unhide];
    } else {
        [app hide];
    }
}

void wintab_macos_quit_app(int32_t pid) {
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (app) {
        [app terminate];
    }
}
