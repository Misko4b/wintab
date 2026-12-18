#import "bridge.h"
#import <Carbon/Carbon.h>
#import <pthread.h>
#import <stdatomic.h>

static CFMachPortRef        g_event_tap = NULL;
static CFRunLoopSourceRef   g_run_loop_source = NULL;
static CFRunLoopRef         g_tap_run_loop = NULL;
static _Atomic BOOL         g_tap_running = NO;
static _Atomic BOOL         g_tap_healthy = NO;

// Owned strictly by the event-tap thread (except generation-safe dismiss check) so
// 1ms rapid Cmd+Tab flicks NEVER race with main-thread HideOverlay!
static _Atomic uint64_t     g_active_hold_mask = 0;
static _Atomic int32_t      g_session_pending = 0;
static _Atomic uint64_t     g_session_gen = 0;
static _Atomic int32_t      g_swallowed_keyup_code = -1;

static const CGEventFlags kRelevantModMask =
    kCGEventFlagMaskCommand |
    kCGEventFlagMaskAlternate |
    kCGEventFlagMaskControl |
    kCGEventFlagMaskShift;

static inline void dispatch_key_to_rust(int32_t kind, int32_t payload) {
    dispatch_async(dispatch_get_main_queue(), ^{
        wintab_rust_on_key_event(kind, payload);
    });
}

static inline int32_t digit_index_from_keycode(CGKeyCode keycode) {
    switch (keycode) {
        case 18: return 0; // 1
        case 19: return 1; // 2
        case 20: return 2; // 3
        case 21: return 3; // 4
        case 23: return 4; // 5
        case 22: return 5; // 6
        case 26: return 6; // 7
        case 28: return 7; // 8
        case 25: return 8; // 9
        default: return -1;
    }
}

static CGEventRef event_tap_callback(CGEventTapProxy proxy,
                                     CGEventType type,
                                     CGEventRef event,
                                     void *userInfo) {
    // Immediate self-healing if macOS ever temporarily disables the tap.
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_event_tap != NULL) {
            CGEventTapEnable(g_event_tap, true);
            atomic_store(&g_tap_healthy, CGEventTapIsEnabled(g_event_tap));
        }
        return event;
    }

    int32_t rust_active = wintab_rust_is_switcher_active();
    int32_t pending = atomic_load(&g_session_pending);
    BOOL is_active = (rust_active != 0) || (pending != 0);

    if (type == kCGEventFlagsChanged) {
        uint64_t hold_mask = atomic_load(&g_active_hold_mask);
        if (hold_mask != 0) {
            CGEventFlags flags = CGEventGetFlags(event);
            if ((flags & hold_mask) == 0) {
                atomic_store(&g_active_hold_mask, 0);
                atomic_store(&g_session_pending, 0);
                dispatch_key_to_rust(WINTAB_KEY_MODIFIER_RELEASED, 0);
            }
        }
        return event;
    }

    if (type == kCGEventKeyUp) {
        CGKeyCode upCode = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        int32_t expected = (int32_t)upCode;
        if (atomic_compare_exchange_strong(&g_swallowed_keyup_code, &expected, -1)) {
            return NULL; // Swallow matching KeyUp for Tab/` so target app never sees stray KeyUp.
        }
        return event;
    }

    if (type != kCGEventKeyDown) {
        return event;
    }

    CGKeyCode keycode = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    CGEventFlags raw_flags = CGEventGetFlags(event);
    CGEventFlags mods = raw_flags & kRelevantModMask;
    BOOL shift = (mods & kCGEventFlagMaskShift) != 0;
    BOOL is_repeat = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0;

    int32_t mode = wintab_rust_get_shortcut_mode();
    BOOL allow_cmd = (mode == WINTAB_SHORTCUT_CMD_TAB || mode == WINTAB_SHORTCUT_BOTH);
    BOOL allow_opt = (mode == WINTAB_SHORTCUT_OPT_TAB || mode == WINTAB_SHORTCUT_BOTH);

    // Check trigger combinations (Tab = 48, Grave/` = 50).
    // Only match when the hold modifier (+ optional Shift) is pressed, with no Control/extra modifier.
    CGEventFlags mods_no_shift = mods & ~kCGEventFlagMaskShift;
    BOOL cmd_only = allow_cmd && (mods_no_shift == kCGEventFlagMaskCommand);
    BOOL opt_only = allow_opt && (mods_no_shift == kCGEventFlagMaskAlternate);

    if ((keycode == 48 || keycode == 50) && (cmd_only || opt_only)) {
        uint64_t hold_mask = cmd_only ? (uint64_t)kCGEventFlagMaskCommand : (uint64_t)kCGEventFlagMaskAlternate;
        if (atomic_load(&g_active_hold_mask) == 0) {
            atomic_fetch_add(&g_session_gen, 1);
            atomic_store(&g_active_hold_mask, hold_mask);
            atomic_store(&g_session_pending, 1);
        }
        atomic_store(&g_swallowed_keyup_code, (int32_t)keycode);
        int32_t kind;
        if (keycode == 48) {
            kind = shift ? WINTAB_KEY_TRIGGER_PREV : WINTAB_KEY_TRIGGER_NEXT;
        } else {
            kind = shift ? WINTAB_KEY_TRIGGER_SAME_APP_PREV : WINTAB_KEY_TRIGGER_SAME_APP_NEXT;
        }
        dispatch_key_to_rust(kind, 0);
        return NULL; // Swallow immediately so macOS built-in switcher never appears.
    }

    if (!is_active) {
        return event;
    }

    // While switcher is active, handle navigation and window controls (layout-independent hardware keycodes).
    switch (keycode) {
        case 48: // Tab
            atomic_store(&g_swallowed_keyup_code, (int32_t)keycode);
            dispatch_key_to_rust(shift ? WINTAB_KEY_TRIGGER_PREV : WINTAB_KEY_TRIGGER_NEXT, 0);
            return NULL;
        case 50: // Grave / Backtick (` / ё)
            atomic_store(&g_swallowed_keyup_code, (int32_t)keycode);
            dispatch_key_to_rust(shift ? WINTAB_KEY_TRIGGER_SAME_APP_PREV : WINTAB_KEY_TRIGGER_SAME_APP_NEXT, 0);
            return NULL;
        case 123: // Left Arrow
            dispatch_key_to_rust(WINTAB_KEY_ARROW_LEFT, 0);
            return NULL;
        case 124: // Right Arrow
            dispatch_key_to_rust(WINTAB_KEY_ARROW_RIGHT, 0);
            return NULL;
        case 126: // Up Arrow
            dispatch_key_to_rust(WINTAB_KEY_ARROW_UP, 0);
            return NULL;
        case 125: // Down Arrow
            dispatch_key_to_rust(WINTAB_KEY_ARROW_DOWN, 0);
            return NULL;
        case 53: // Escape
            atomic_store(&g_active_hold_mask, 0);
            atomic_store(&g_session_pending, 0);
            dispatch_key_to_rust(WINTAB_KEY_ESCAPE, 0);
            return NULL;
        case 36: // Return
        case 76: // Keypad Enter
        case 49: // Space
            atomic_store(&g_active_hold_mask, 0);
            atomic_store(&g_session_pending, 0);
            dispatch_key_to_rust(WINTAB_KEY_COMMIT, 0);
            return NULL;
        case 13: // W (close window; ignore autorepeat)
            if (!is_repeat) {
                dispatch_key_to_rust(WINTAB_KEY_CLOSE_WINDOW, 0);
            }
            return NULL;
        case 12: // Q (quit app; ignore autorepeat)
            if (!is_repeat) {
                dispatch_key_to_rust(WINTAB_KEY_QUIT_APP, 0);
            }
            return NULL;
        case 46: // M (minimize/unminimize)
            if (!is_repeat) {
                dispatch_key_to_rust(WINTAB_KEY_MINIMIZE_WINDOW, 0);
            }
            return NULL;
        case 3: // F (fullscreen/zoom toggle)
            if (!is_repeat) {
                dispatch_key_to_rust(WINTAB_KEY_FULLSCREEN_WINDOW, 0);
            }
            return NULL;
        case 4: // H (hide/unhide app)
            if (!is_repeat) {
                dispatch_key_to_rust(WINTAB_KEY_HIDE_APP, 0);
            }
            return NULL;
        default: {
            int32_t digit = digit_index_from_keycode(keycode);
            if (digit >= 0 && !is_repeat) {
                atomic_store(&g_active_hold_mask, 0);
                atomic_store(&g_session_pending, 0);
                dispatch_key_to_rust(WINTAB_KEY_NUMBER, digit);
                return NULL;
            }
            break;
        }
    }

    return event;
}

static void *event_tap_thread_main(void *arg) {
    @autoreleasepool {
        pthread_setname_np("com.wintab.eventtap");
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

        CGEventMask mask =
            CGEventMaskBit(kCGEventKeyDown) |
            CGEventMaskBit(kCGEventKeyUp) |
            CGEventMaskBit(kCGEventFlagsChanged);

        CFMachPortRef tap = CGEventTapCreate(
            kCGSessionEventTap,
            kCGHeadInsertEventTap,
            kCGEventTapOptionDefault,
            mask,
            event_tap_callback,
            NULL
        );

        if (tap == NULL) {
            atomic_store(&g_tap_healthy, NO);
            atomic_store(&g_tap_running, NO);
            return NULL;
        }

        CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
        CFRunLoopRef rl = CFRunLoopGetCurrent();

        g_event_tap = tap;
        g_run_loop_source = source;
        g_tap_run_loop = rl;
        CFRetain(rl);

        CFRunLoopAddSource(rl, source, kCFRunLoopCommonModes);
        CGEventTapEnable(tap, true);
        atomic_store(&g_tap_healthy, CGEventTapIsEnabled(tap));

        CFRunLoopRun();

        CGEventTapEnable(tap, false);
        CFRunLoopRemoveSource(rl, source, kCFRunLoopCommonModes);
        CFRelease(source);
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        CFRelease(rl);

        g_event_tap = NULL;
        g_run_loop_source = NULL;
        g_tap_run_loop = NULL;
        atomic_store(&g_tap_healthy, NO);
        atomic_store(&g_tap_running, NO);
    }
    return NULL;
}

void wintab_event_tap_start(void) {
    BOOL expected = NO;
    if (!atomic_compare_exchange_strong(&g_tap_running, &expected, YES)) {
        return;
    }
    pthread_t tid;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&tid, &attr, event_tap_thread_main, NULL) != 0) {
        atomic_store(&g_tap_running, NO);
        atomic_store(&g_tap_healthy, NO);
    }
    pthread_attr_destroy(&attr);
}

void wintab_event_tap_stop(void) {
    atomic_store(&g_active_hold_mask, 0);
    atomic_store(&g_session_pending, 0);
    CFRunLoopRef rl = g_tap_run_loop;
    if (rl != NULL) {
        CFRunLoopStop(rl);
    }
}

BOOL wintab_event_tap_is_healthy(void) {
    if (g_event_tap == NULL) {
        return NO;
    }
    BOOL enabled = CGEventTapIsEnabled(g_event_tap);
    atomic_store(&g_tap_healthy, enabled);
    return enabled;
}

void wintab_event_tap_notify_dismissed(void) {
    // Only clear if Rust switcher is inactive AND no hold modifier is physically held.
    // Never wipe an in-flight rapid Cmd+Tab session!
    if (wintab_rust_is_switcher_active() == 0) {
        CGEventFlags liveFlags = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
        uint64_t hold = atomic_load(&g_active_hold_mask);
        if (hold == 0 || (liveFlags & hold) == 0) {
            atomic_store(&g_session_pending, 0);
            atomic_store(&g_active_hold_mask, 0);
        }
    }
}

void wintab_event_tap_ensure_healthy(void) {
    wintab_event_tap_notify_dismissed();

    if (g_event_tap != NULL) {
        if (!CGEventTapIsEnabled(g_event_tap)) {
            CGEventTapEnable(g_event_tap, true);
        }
        atomic_store(&g_tap_healthy, CGEventTapIsEnabled(g_event_tap));
        return;
    }

    if (AXIsProcessTrusted()) {
        wintab_event_tap_start();
    }
}
