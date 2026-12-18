#ifndef WINTAB_BRIDGE_H
#define WINTAB_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Shortcut preset modes
enum {
    WINTAB_SHORTCUT_CMD_TAB = 0,   // Cmd+Tab (all windows) & Cmd+` (same app)
    WINTAB_SHORTCUT_OPT_TAB = 1,   // Opt+Tab (all windows) & Opt+` (same app)
    WINTAB_SHORTCUT_BOTH    = 2    // Both Cmd+Tab and Opt+Tab
};

// Preview capture modes
enum {
    WINTAB_PREVIEW_ON_DEMAND           = 0, // Live thumbnails, single-shot on demand (no background stream)
    WINTAB_PREVIEW_NO_SCREEN_RECORDING = 1  // Zero screen capture calls (icons + titles only, 0 recording alerts)
};

// Space filtering modes
enum {
    WINTAB_SPACES_ALL     = 0,     // Show windows across all Spaces
    WINTAB_SPACES_CURRENT = 1      // Show only current Space windows
};

// UI Languages
enum {
    WINTAB_LANG_EN = 0,
    WINTAB_LANG_RU = 1
};

// Input & UI events dispatched from native macOS layer -> Rust state machine
enum {
    WINTAB_KEY_TRIGGER_NEXT          = 1,
    WINTAB_KEY_TRIGGER_PREV          = 2,
    WINTAB_KEY_TRIGGER_SAME_APP_NEXT = 3,
    WINTAB_KEY_TRIGGER_SAME_APP_PREV = 4,
    WINTAB_KEY_ARROW_LEFT            = 5,
    WINTAB_KEY_ARROW_RIGHT           = 6,
    WINTAB_KEY_ARROW_UP              = 7,
    WINTAB_KEY_ARROW_DOWN            = 8,
    WINTAB_KEY_ESCAPE                = 9,
    WINTAB_KEY_COMMIT                = 10,
    WINTAB_KEY_CLOSE_WINDOW          = 11,
    WINTAB_KEY_QUIT_APP              = 12,
    WINTAB_KEY_MINIMIZE_WINDOW       = 13,
    WINTAB_KEY_HIDE_APP              = 14,
    WINTAB_KEY_NUMBER                = 15, // payload = 0..8
    WINTAB_KEY_MOUSE_HOVER           = 16, // payload = card index
    WINTAB_KEY_MOUSE_CLICK           = 17, // payload = card index
    WINTAB_KEY_MOUSE_CLOSE           = 18, // payload = card index (red traffic light)
    WINTAB_KEY_SCROLL_NEXT           = 19,
    WINTAB_KEY_SCROLL_PREV           = 20,
    WINTAB_KEY_MODIFIER_RELEASED     = 22,
    WINTAB_KEY_FULLSCREEN_WINDOW     = 23, // F key while active
    WINTAB_KEY_MOUSE_MINIMIZE        = 24, // payload = card index (yellow traffic light)
    WINTAB_KEY_MOUSE_FULLSCREEN      = 25, // payload = card index (green traffic light)
    WINTAB_KEY_REVEAL_OVERLAY_NOW    = 26, // fired by 70ms fast-switch timer if still active
    WINTAB_KEY_MOUSE_QUIT            = 27  // payload = card index (4th power/Cmd+Q button)
};

// Menu bar actions dispatched from native menu -> Rust
enum {
    WINTAB_MENU_SET_SHORTCUT_MODE    = 1,
    WINTAB_MENU_SET_PREVIEW_MODE     = 2,
    WINTAB_MENU_SET_SPACE_SCOPE      = 3,
    WINTAB_MENU_TOGGLE_MINIMIZED     = 4,
    WINTAB_MENU_TOGGLE_LAUNCH_LOGIN  = 5,
    WINTAB_MENU_REFRESH_PERMISSIONS  = 6,
    WINTAB_MENU_OPEN_ACCESSIBILITY   = 7,
    WINTAB_MENU_OPEN_SCREEN_REC      = 8,
    WINTAB_MENU_CLEAR_THUMB_CACHE    = 9,
    WINTAB_MENU_REBUILD_EVENT_TAP    = 10,
    WINTAB_MENU_SET_LANGUAGE         = 11
};

// Raw window info passed from Objective-C -> Rust
typedef struct {
    uint32_t    window_id;
    int32_t     pid;
    int32_t     z_order;
    uint64_t    space_id;
    int32_t     x;
    int32_t     y;
    int32_t     width;
    int32_t     height;
    uint8_t     is_minimized;
    uint8_t     is_hidden;
    uint8_t     is_fullscreen;
    uint8_t     is_on_current_space;
    uint8_t     is_focused;
    const char *app_name;
    const char *window_title;
    const char *bundle_id;
} WinTabNativeWindow;

// Render-ready card passed from Rust -> Objective-C overlay UI
typedef struct {
    uint32_t    window_id;
    int32_t     pid;
    const char *app_name;
    const char *window_title;
    uint8_t     is_selected;
    uint8_t     is_minimized;
    uint8_t     is_hidden;
    uint8_t     is_fullscreen;
    uint8_t     is_on_other_space;
    uint8_t     shortcut_digit; // 1..9 or 0
} WinTabRenderItem;

// ============================================================================
// Callbacks implemented in Rust (called from Objective-C)
// ============================================================================
extern void    wintab_rust_on_app_ready(void);
extern void    wintab_rust_on_key_event(int32_t kind, int32_t payload);
extern void    wintab_rust_on_window_focused(uint32_t window_id, int32_t pid);
extern void    wintab_rust_on_app_terminated(int32_t pid);
extern void    wintab_rust_on_windows_snapshot(const WinTabNativeWindow *items,
                                               size_t count,
                                               uint64_t active_space_id,
                                               int32_t frontmost_pid);
extern void    wintab_rust_on_menu_action(int32_t action, int32_t value);
extern int32_t wintab_rust_is_switcher_active(void);
extern int32_t wintab_rust_get_shortcut_mode(void);
extern void    wintab_rust_on_watchdog_tick(int32_t tap_healthy,
                                            int32_t ax_granted,
                                            int32_t sr_granted);

// ============================================================================
// Functions implemented in Objective-C (called from Rust)
// ============================================================================
extern void    wintab_macos_init_and_run(int32_t shortcut_mode,
                                         int32_t preview_mode,
                                         int32_t space_scope,
                                         int32_t show_minimized,
                                         int32_t launch_at_login,
                                         int32_t language);
extern void    wintab_macos_request_windows_refresh(int32_t sync_fast);
extern void    wintab_macos_schedule_overlay_reveal(int32_t delay_ms, int32_t token);
extern void    wintab_macos_cancel_overlay_reveal(void);
extern void    wintab_macos_show_overlay(const WinTabRenderItem *items,
                                         size_t count,
                                         int32_t columns,
                                         int32_t selected_index,
                                         int32_t preview_mode,
                                         int32_t language,
                                         const char *header_hint);
extern void    wintab_macos_update_selection(int32_t selected_index);
extern void    wintab_macos_hide_overlay(void);
extern void    wintab_macos_focus_window(uint32_t window_id, int32_t pid);
extern void    wintab_macos_close_window(uint32_t window_id, int32_t pid);
extern void    wintab_macos_minimize_toggle(uint32_t window_id, int32_t pid);
extern void    wintab_macos_fullscreen_toggle(uint32_t window_id, int32_t pid);
extern void    wintab_macos_hide_app_toggle(int32_t pid);
extern void    wintab_macos_quit_app(int32_t pid);
extern void    wintab_macos_capture_thumbnails_async(const uint32_t *window_ids,
                                                     size_t count,
                                                     int32_t preview_mode);
extern void    wintab_macos_capture_single_background(uint32_t window_id,
                                                      int32_t preview_mode);
extern void    wintab_macos_evict_thumbnails_except(const uint32_t *window_ids,
                                                    size_t count);
extern void    wintab_macos_clear_thumbnail_cache(void);
extern void    wintab_macos_sync_menu_state(int32_t shortcut_mode,
                                            int32_t preview_mode,
                                            int32_t space_scope,
                                            int32_t show_minimized,
                                            int32_t launch_at_login,
                                            int32_t language,
                                            int32_t tap_healthy,
                                            int32_t ax_granted,
                                            int32_t sr_granted);
extern int32_t wintab_macos_set_launch_at_login(int32_t enabled);
extern int32_t wintab_macos_is_launch_at_login_enabled(void);
extern int32_t wintab_macos_check_accessibility(int32_t prompt);
extern int32_t wintab_macos_check_screen_recording(int32_t prompt);
extern void    wintab_macos_open_privacy_pane(int32_t pane);
extern void    wintab_macos_rebuild_event_tap(void);
extern void    wintab_macos_run_diagnostics(void);

// Internal ObjC cross-module helpers (not called from Rust)
#ifdef __OBJC__
#import <Cocoa/Cocoa.h>

void wintab_event_tap_start(void);
void wintab_event_tap_stop(void);
BOOL wintab_event_tap_is_healthy(void);
void wintab_event_tap_ensure_healthy(void);
void wintab_event_tap_notify_dismissed(void);

void wintab_window_ops_init(void);
void wintab_window_ops_refresh_observers(void);
void wintab_window_ops_enumerate(BOOL sync_fast);
void wintab_window_ops_on_space_changed(void);
uint32_t wintab_window_ops_focused_window_id(pid_t pid);

void wintab_capture_init(void);
CGImageRef _Nullable wintab_capture_get_cached(uint32_t window_id);
void wintab_capture_batch_async(const uint32_t *window_ids, size_t count, int32_t preview_mode, void (^on_updated)(uint32_t wid));
void wintab_capture_single_async(uint32_t window_id, int32_t preview_mode, void (^ _Nullable on_updated)(uint32_t wid));
void wintab_capture_evict_except(const uint32_t *window_ids, size_t count);
void wintab_capture_clear_all(void);
NSUInteger wintab_capture_cache_count(void);
BOOL wintab_capture_has_permission(BOOL prompt);

void wintab_overlay_init(void);
void wintab_overlay_show(const WinTabRenderItem *items,
                         size_t count,
                         int32_t columns,
                         int32_t selected_index,
                         int32_t preview_mode,
                         int32_t language,
                         NSString *header_hint);
void wintab_overlay_update_selection(int32_t selected_index);
void wintab_overlay_refresh_thumbnail(uint32_t window_id);
void wintab_overlay_hide(void);
BOOL wintab_overlay_is_visible(void);

#endif // __OBJC__

#ifdef __cplusplus
}
#endif

#endif // WINTAB_BRIDGE_H
