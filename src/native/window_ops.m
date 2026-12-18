#import "bridge.h"
#import <ApplicationServices/ApplicationServices.h>
#import <dlfcn.h>
#import <os/lock.h>

// Dynamically resolved private SkyLight / ApplicationServices symbols (verified on macOS 26.2)
typedef uint32_t CGSConnectionID;
typedef uint64_t CGSSpaceID;

typedef CGSConnectionID (*SLSMainConnectionID_fn)(void);
typedef CGSSpaceID (*SLSGetActiveSpace_fn)(CGSConnectionID cid);
typedef CFArrayRef (*SLSCopyManagedDisplaySpaces_fn)(CGSConnectionID cid);
typedef CFArrayRef (*SLSCopySpacesForWindows_fn)(CGSConnectionID cid, int mask, CFArrayRef windowIDs);
typedef CGError (*SLPSSetFrontProcessWithOptions_fn)(const ProcessSerialNumber *psn, uint32_t wid, uint32_t mode);
typedef CGError (*SLPSPostEventRecordTo_fn)(const ProcessSerialNumber *psn, uint8_t *bytes);
typedef AXError (*AXUIElementGetWindow_fn)(AXUIElementRef element, CGWindowID *outWid);
typedef OSStatus (*GetProcessForPID_fn)(pid_t pid, ProcessSerialNumber *psn);

static SLSMainConnectionID_fn             fn_SLSMainConnectionID = NULL;
static SLSGetActiveSpace_fn               fn_SLSGetActiveSpace = NULL;
static SLSCopyManagedDisplaySpaces_fn     fn_SLSCopyManagedDisplaySpaces = NULL;
static SLSCopySpacesForWindows_fn         fn_SLSCopySpacesForWindows = NULL;
static SLPSSetFrontProcessWithOptions_fn  fn_SLPSSetFrontProcessWithOptions = NULL;
static SLPSPostEventRecordTo_fn           fn_SLPSPostEventRecordTo = NULL;
static AXUIElementGetWindow_fn            fn_AXUIElementGetWindow = NULL;
static GetProcessForPID_fn                fn_GetProcessForPID = NULL;

static void resolve_private_symbols(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        if (skylight) {
            fn_SLSMainConnectionID = (SLSMainConnectionID_fn)dlsym(skylight, "SLSMainConnectionID");
            fn_SLSGetActiveSpace = (SLSGetActiveSpace_fn)dlsym(skylight, "SLSGetActiveSpace");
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

// Per-PID resilient AX cache: an AX timeout for one app NEVER wipes another app or its own previous state!
static os_unfair_lock g_ax_cache_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSNumber *, NSDictionary<NSNumber *, WinTabAXMeta *> *> *g_ax_by_pid = nil;
static NSMutableDictionary<NSNumber *, NSValue *> *g_observers = nil; // pid -> AXObserverRef
static dispatch_queue_t g_ax_queue = NULL;
static uint32_t g_last_focused_wid = 0;
static pid_t    g_last_focused_pid = 0;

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
        // Strictly accept standard windows and dialogs; reject popovers, floating toolbars,
        // Chrome omnibox dropdowns, tooltips, sheets, and unknown auxiliary windows.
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

static void refresh_ax_cache_for_pid(pid_t pid) {
    if (!AXIsProcessTrusted() || pid <= 0 || pid == getpid()) return;

    AXUIElementRef appEl = AXUIElementCreateApplication(pid);
    if (!appEl) return;
    AXUIElementSetMessagingTimeout(appEl, 0.25f);

    CFTypeRef windowsVal = NULL;
    AXError err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute, &windowsVal);
    if (err == kAXErrorSuccess && windowsVal) {
        NSMutableDictionary<NSNumber *, WinTabAXMeta *> *appWins = [NSMutableDictionary dictionary];
        if (CFGetTypeID(windowsVal) == CFArrayGetTypeID()) {
            NSArray *axWins = (__bridge NSArray *)windowsVal;
            for (id item in axWins) {
                AXUIElementRef winEl = (__bridge AXUIElementRef)item;
                uint32_t wid = ax_window_id(winEl);
                if (wid == 0) continue;

                BOOL isMin = ax_copy_bool(winEl, kAXMinimizedAttribute);
                CGRect frame = ax_copy_frame(winEl);
                if (!is_real_ax_window(winEl, isMin, frame)) {
                    continue;
                }

                WinTabAXMeta *meta = [WinTabAXMeta new];
                meta.windowId = wid;
                meta.pid = pid;
                meta.title = ax_copy_string(winEl, kAXTitleAttribute) ?: @"";
                meta.isMinimized = isMin;
                meta.isFullscreen = ax_copy_bool(winEl, CFSTR("AXFullScreen"));
                meta.frame = frame;
                appWins[@(wid)] = meta;
            }
        }
        CFRelease(windowsVal);

        // Only replace this PID's cache on AX success — timeouts keep last known stable state!
        os_unfair_lock_lock(&g_ax_cache_lock);
        g_ax_by_pid[@(pid)] = appWins;
        os_unfair_lock_unlock(&g_ax_cache_lock);
    }
    CFRelease(appEl);
}

static void refresh_ax_cache_all_blocking(void) {
    if (!AXIsProcessTrusted()) return;

    pid_t selfPid = getpid();
    NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
    NSMutableSet<NSNumber *> *alivePids = [NSMutableSet set];

    for (NSRunningApplication *app in apps) {
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        pid_t pid = app.processIdentifier;
        if (pid <= 0 || pid == selfPid) continue;
        [alivePids addObject:@(pid)];
        refresh_ax_cache_for_pid(pid);
    }

    // Prune terminated PIDs.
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
                    refresh_ax_cache_for_pid(pid);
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

// Collects active Space IDs across ALL connected displays (fixes multi-monitor Space detection!).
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
    pid_t frontPid = frontApp ? frontApp.processIdentifier : 0;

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
    if (allow_ax_focus_query && frontPid > 0 && frontPid != selfPid) {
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
        BOOL isFullscreen = ax ? ax.isFullscreen : NO;

        BOOL hasAnySpace = YES;
        BOOL onCurrentSpace = isOnScreen;
        uint64_t spaceId = primarySpace;
        if (!isOnScreen) {
            spaceId = inspect_window_spaces(cid, wid, activeSpaces, &hasAnySpace, &onCurrentSpace);
        }

        // Strict deterministic ghost elimination:
        // 1. Off-screen helper windows belonging to NO Space (e.g. internal 500x500 backing windows)
        //    and not minimized/hidden/AX -> reject!
        if (!isOnScreen && !hasAnySpace && !isMinimized && !isHidden && ax == nil) {
            continue;
        }
        // 2. When AX has scanned this app, trust AX strictly for windows on active Spaces!
        //    This permanently eliminates transient popups (like Chrome's 1169x218 omnibox/autocomplete)
        //    even when they flicker on=0 <-> on=1, keeping window count 100% stable!
        if (axTrusted && pidAxMap != nil) {
            if (ax == nil) {
                // Keep real windows on OTHER Spaces (kAXWindowsAttribute may omit non-active Spaces),
                // ONLY if they belong to a real non-active Space and have normal window dimensions.
                BOOL validOtherSpaceWindow = (!onCurrentSpace && hasAnySpace && !isMinimized &&
                                              bounds.size.width >= 150.0 && bounds.size.height >= 100.0);
                if (!validOtherSpaceWindow) {
                    continue;
                }
            }
        } else {
            // AX not granted or PID not yet scanned: only include real visible or real other-Space windows.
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

        // Multi-monitor safe focused window check:
        // If frontFocusedWid is unknown, pick the FIRST visible window of frontPid (regardless of monitor Z!).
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

    wintab_rust_on_windows_snapshot(cItems, count, primarySpace);
    free(cItems);
}

void wintab_window_ops_enumerate(BOOL sync_fast) {
    if (sync_fast) {
        // Ultra-fast synchronous path (~2-4ms, zero blocking AX IPC!) for instant Cmd+Tab.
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

void wintab_macos_focus_window(uint32_t window_id, int32_t pid) {
    resolve_private_symbols();

    // Immediately record target as focused in local cache so back-to-back 20ms Cmd+Tab toggles
    // always see the newly focused window even before NSWorkspace notification arrives!
    os_unfair_lock_lock(&g_ax_cache_lock);
    g_last_focused_wid = window_id;
    g_last_focused_pid = pid;
    os_unfair_lock_unlock(&g_ax_cache_lock);

    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!app) return;

    if (app.isHidden) {
        [app unhide];
    }

    AXUIElementRef axWin = find_ax_window(pid, window_id);
    if (axWin && ax_copy_bool(axWin, kAXMinimizedAttribute)) {
        AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute, kCFBooleanFalse);
    }

    // 1. Activate target app & exact window via SkyLight (without raising unrelated windows of same app).
    ProcessSerialNumber psn = {0, 0};
    BOOL skylightOk = NO;
    if (fn_GetProcessForPID && fn_GetProcessForPID(pid, &psn) == noErr) {
        if (fn_SLPSSetFrontProcessWithOptions) {
            CGError err = fn_SLPSSetFrontProcessWithOptions(&psn, window_id, 0x200);
            make_key_window_skylight(&psn, window_id);
            skylightOk = (err == kCGErrorSuccess);
        }
    }

    // 2. Always assert activation ignoring other apps (WITHOUT AllWindows!) so macOS 26
    //    reliably switches focus across monitors even from a non-activating accessory daemon.
    if (!skylightOk || !app.isActive) {
        [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
    }

    // 3. Raise & make main AFTER activation so Electron, Chromium, and native apps honor window Z-order.
    if (axWin) {
        AXUIElementSetAttributeValue(axWin, kAXMainAttribute, kCFBooleanTrue);
        AXUIElementPerformAction(axWin, kAXRaiseAction);
        CFRelease(axWin);
    }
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

    // First try native AXFullScreen toggle (green macOS traffic light behavior).
    BOOL isFs = ax_copy_bool(axWin, CFSTR("AXFullScreen"));
    AXError err = AXUIElementSetAttributeValue(axWin, CFSTR("AXFullScreen"), isFs ? kCFBooleanFalse : kCFBooleanTrue);
    if (err != kAXErrorSuccess) {
        // Fallback: press the window's green FullScreen / Zoom button directly.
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
