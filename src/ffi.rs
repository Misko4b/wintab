use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Mutex, OnceLock};

use crate::config::{Config, Language, PreviewMode, ShortcutMode, SpaceScope};
use crate::switcher::{InputEvent, SwitcherEffect, SwitcherEngine};
use crate::window::WindowInfo;

// Lock-free atomic state read directly from the real-time CGEventTap thread (< 10 ns).
static SWITCHER_ACTIVE: AtomicI32 = AtomicI32::new(0);
static SHORTCUT_MODE: AtomicI32 = AtomicI32::new(0);

#[repr(C)]
pub struct WinTabNativeWindow {
    pub window_id: u32,
    pub pid: i32,
    pub z_order: i32,
    pub space_id: u64,
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
    pub is_minimized: u8,
    pub is_hidden: u8,
    pub is_fullscreen: u8,
    pub is_on_current_space: u8,
    pub is_focused: u8,
    pub app_name: *const c_char,
    pub window_title: *const c_char,
    pub bundle_id: *const c_char,
}

#[repr(C)]
pub struct WinTabRenderItem {
    pub window_id: u32,
    pub pid: i32,
    pub app_name: *const c_char,
    pub window_title: *const c_char,
    pub is_selected: u8,
    pub is_minimized: u8,
    pub is_hidden: u8,
    pub is_fullscreen: u8,
    pub is_on_other_space: u8,
    pub shortcut_digit: u8,
}

unsafe extern "C" {
    pub fn wintab_macos_init_and_run(
        shortcut_mode: i32,
        preview_mode: i32,
        space_scope: i32,
        show_minimized: i32,
        launch_at_login: i32,
        language: i32,
    );
    pub fn wintab_macos_request_windows_refresh(sync_fast: i32);
    pub fn wintab_macos_schedule_overlay_reveal(delay_ms: i32, token: i32);
    pub fn wintab_macos_cancel_overlay_reveal();
    pub fn wintab_macos_show_overlay(
        items: *const WinTabRenderItem,
        count: usize,
        columns: i32,
        selected_index: i32,
        preview_mode: i32,
        language: i32,
        header_hint: *const c_char,
    );
    pub fn wintab_macos_update_selection(selected_index: i32);
    pub fn wintab_macos_hide_overlay();
    pub fn wintab_macos_focus_window(window_id: u32, pid: i32);
    pub fn wintab_macos_close_window(window_id: u32, pid: i32);
    pub fn wintab_macos_minimize_toggle(window_id: u32, pid: i32);
    pub fn wintab_macos_fullscreen_toggle(window_id: u32, pid: i32);
    pub fn wintab_macos_hide_app_toggle(pid: i32);
    pub fn wintab_macos_quit_app(pid: i32);
    pub fn wintab_macos_capture_thumbnails_async(
        window_ids: *const u32,
        count: usize,
        preview_mode: i32,
    );
    pub fn wintab_macos_capture_single_background(window_id: u32, preview_mode: i32);
    pub fn wintab_macos_evict_thumbnails_except(window_ids: *const u32, count: usize);
    pub fn wintab_macos_clear_thumbnail_cache();
    pub fn wintab_macos_sync_menu_state(
        shortcut_mode: i32,
        preview_mode: i32,
        space_scope: i32,
        show_minimized: i32,
        launch_at_login: i32,
        language: i32,
        tap_healthy: i32,
        ax_granted: i32,
        sr_granted: i32,
    );
    pub fn wintab_macos_set_launch_at_login(enabled: i32) -> i32;
    pub fn wintab_macos_is_launch_at_login_enabled() -> i32;
    pub fn wintab_macos_check_accessibility(prompt: i32) -> i32;
    pub fn wintab_macos_check_screen_recording(prompt: i32) -> i32;
    pub fn wintab_macos_open_privacy_pane(pane: i32);
    pub fn wintab_macos_rebuild_event_tap();
    pub fn wintab_macos_run_diagnostics();
}

struct AppState {
    config: Config,
    engine: SwitcherEngine,
    tap_healthy: i32,
    ax_granted: i32,
    sr_granted: i32,
}

static STATE: OnceLock<Mutex<AppState>> = OnceLock::new();

fn state() -> &'static Mutex<AppState> {
    STATE.get_or_init(|| {
        let mut config = Config::load();
        let installed = unsafe { wintab_macos_is_launch_at_login_enabled() != 0 };
        if installed {
            config.launch_at_login = true;
        }
        SHORTCUT_MODE.store(config.shortcut_mode as i32, Ordering::Relaxed);
        Mutex::new(AppState {
            config,
            engine: SwitcherEngine::new(),
            tap_healthy: 0,
            ax_granted: 0,
            sr_granted: 0,
        })
    })
}

pub fn run_app() {
    let cfg = {
        let guard = state().lock().unwrap();
        guard.config.clone()
    };
    SHORTCUT_MODE.store(cfg.shortcut_mode as i32, Ordering::Release);
    unsafe {
        wintab_macos_init_and_run(
            cfg.shortcut_mode as i32,
            cfg.preview_mode as i32,
            cfg.space_scope as i32,
            if cfg.show_minimized { 1 } else { 0 },
            if cfg.launch_at_login { 1 } else { 0 },
            cfg.language as i32,
        );
    }
}

pub fn run_diagnostics() {
    unsafe {
        wintab_macos_run_diagnostics();
    }
}

fn cstr_to_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() }
}

fn map_key_event(kind: i32, payload: i32) -> Option<InputEvent> {
    match kind {
        1 => Some(InputEvent::TriggerNext),
        2 => Some(InputEvent::TriggerPrev),
        3 => Some(InputEvent::TriggerSameAppNext),
        4 => Some(InputEvent::TriggerSameAppPrev),
        5 => Some(InputEvent::ArrowLeft),
        6 => Some(InputEvent::ArrowRight),
        7 => Some(InputEvent::ArrowUp),
        8 => Some(InputEvent::ArrowDown),
        9 => Some(InputEvent::Escape),
        10 => Some(InputEvent::Commit),
        11 => Some(InputEvent::CloseWindow),
        12 => Some(InputEvent::QuitApp),
        13 => Some(InputEvent::MinimizeWindow),
        14 => Some(InputEvent::HideApp),
        15 if payload >= 0 => Some(InputEvent::Number(payload as usize)),
        16 if payload >= 0 => Some(InputEvent::MouseHover(payload as usize)),
        17 if payload >= 0 => Some(InputEvent::MouseClick(payload as usize)),
        18 if payload >= 0 => Some(InputEvent::MouseClose(payload as usize)),
        19 => Some(InputEvent::ScrollNext),
        20 => Some(InputEvent::ScrollPrev),
        22 => Some(InputEvent::ModifierReleased),
        23 => Some(InputEvent::FullscreenWindow),
        24 if payload >= 0 => Some(InputEvent::MouseMinimize(payload as usize)),
        25 if payload >= 0 => Some(InputEvent::MouseFullscreen(payload as usize)),
        26 => Some(InputEvent::RevealOverlayNow(payload)),
        27 if payload >= 0 => Some(InputEvent::MouseQuit(payload as usize)),
        _ => None,
    }
}

fn execute_effects(effects: Vec<SwitcherEffect>, preview_mode: PreviewMode, language: Language) {
    for effect in effects {
        match effect {
            SwitcherEffect::ScheduleOverlayReveal { delay_ms, token } => unsafe {
                wintab_macos_schedule_overlay_reveal(delay_ms, token);
            },
            SwitcherEffect::CancelOverlayReveal => unsafe {
                wintab_macos_cancel_overlay_reveal();
            },
            SwitcherEffect::ShowOverlay {
                items,
                columns,
                selected_index,
                header_hint,
            } => {
                let owned_strings: Vec<(CString, CString)> = items
                    .iter()
                    .map(|w| {
                        let app = CString::new(w.app_name.replace('\0', "")).unwrap_or_default();
                        let title =
                            CString::new(w.display_title().replace('\0', "")).unwrap_or_default();
                        (app, title)
                    })
                    .collect();

                let c_items: Vec<WinTabRenderItem> = items
                    .iter()
                    .enumerate()
                    .map(|(i, w)| WinTabRenderItem {
                        window_id: w.window_id,
                        pid: w.pid,
                        app_name: owned_strings[i].0.as_ptr(),
                        window_title: owned_strings[i].1.as_ptr(),
                        is_selected: if i == selected_index { 1 } else { 0 },
                        is_minimized: if w.is_minimized { 1 } else { 0 },
                        is_hidden: if w.is_hidden { 1 } else { 0 },
                        is_fullscreen: if w.is_fullscreen { 1 } else { 0 },
                        is_on_other_space: if !w.is_on_current_space { 1 } else { 0 },
                        shortcut_digit: if i < 9 { (i + 1) as u8 } else { 0 },
                    })
                    .collect();

                let c_hint = CString::new(header_hint.replace('\0', "")).unwrap_or_default();
                unsafe {
                    wintab_macos_show_overlay(
                        c_items.as_ptr(),
                        c_items.len(),
                        columns as i32,
                        selected_index as i32,
                        preview_mode as i32,
                        language as i32,
                        c_hint.as_ptr(),
                    );
                }
            }
            SwitcherEffect::UpdateSelection(idx) => unsafe {
                wintab_macos_update_selection(idx as i32);
            },
            SwitcherEffect::HideOverlay => unsafe {
                wintab_macos_hide_overlay();
            },
            SwitcherEffect::FocusWindow { window_id, pid } => unsafe {
                wintab_macos_focus_window(window_id, pid);
            },
            SwitcherEffect::CloseWindow { window_id, pid } => unsafe {
                wintab_macos_close_window(window_id, pid);
            },
            SwitcherEffect::ToggleMinimize { window_id, pid } => unsafe {
                wintab_macos_minimize_toggle(window_id, pid);
            },
            SwitcherEffect::ToggleFullscreen { window_id, pid } => unsafe {
                wintab_macos_fullscreen_toggle(window_id, pid);
            },
            SwitcherEffect::ToggleHideApp { pid } => unsafe {
                wintab_macos_hide_app_toggle(pid);
            },
            SwitcherEffect::QuitApp { pid } => unsafe {
                wintab_macos_quit_app(pid);
            },
            SwitcherEffect::CaptureThumbnails(ids) => {
                if !ids.is_empty() {
                    unsafe {
                        wintab_macos_capture_thumbnails_async(
                            ids.as_ptr(),
                            ids.len(),
                            preview_mode as i32,
                        );
                    }
                }
            }
            SwitcherEffect::CaptureSingleBackground(wid) => unsafe {
                wintab_macos_capture_single_background(wid, preview_mode as i32);
            },
            SwitcherEffect::EvictThumbnailsExcept(ids) => unsafe {
                wintab_macos_evict_thumbnails_except(ids.as_ptr(), ids.len());
            },
        }
    }
}

fn push_menu_state(st: &AppState) {
    unsafe {
        wintab_macos_sync_menu_state(
            st.config.shortcut_mode as i32,
            st.config.preview_mode as i32,
            st.config.space_scope as i32,
            if st.config.show_minimized { 1 } else { 0 },
            if st.config.launch_at_login { 1 } else { 0 },
            st.config.language as i32,
            st.tap_healthy,
            st.ax_granted,
            st.sr_granted,
        );
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn wintab_rust_on_app_ready() {
    let preview_mode = {
        let guard = state().lock().unwrap();
        guard.config.preview_mode
    };
    unsafe {
        wintab_macos_request_windows_refresh(0);
    }
    let live_ids = {
        let guard = state().lock().unwrap();
        guard.engine.registry.live_window_ids()
    };
    if preview_mode == PreviewMode::OnDemand && !live_ids.is_empty() {
        unsafe {
            wintab_macos_capture_thumbnails_async(
                live_ids.as_ptr(),
                live_ids.len(),
                preview_mode as i32,
            );
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn wintab_rust_is_switcher_active() -> i32 {
    SWITCHER_ACTIVE.load(Ordering::Acquire)
}

#[unsafe(no_mangle)]
pub extern "C" fn wintab_rust_get_shortcut_mode() -> i32 {
    SHORTCUT_MODE.load(Ordering::Acquire)
}

#[unsafe(no_mangle)]
pub extern "C" fn wintab_rust_on_key_event(kind: i32, payload: i32) {
    let Some(event) = map_key_event(kind, payload) else {
        return;
    };

    let needs_fast_refresh = matches!(
        event,
        InputEvent::TriggerNext
            | InputEvent::TriggerPrev
            | InputEvent::TriggerSameAppNext
            | InputEvent::TriggerSameAppPrev
    ) && SWITCHER_ACTIVE.load(Ordering::Acquire) == 0;

    if needs_fast_refresh {
        unsafe {
            wintab_macos_request_windows_refresh(1);
        }
    }

    let (effects, preview_mode, language, is_active) = {
        let mut guard = state().lock().unwrap();
        let cfg = guard.config.clone();
        let effects = guard.engine.handle_input(event, &cfg);
        let active = guard.engine.active;
        (effects, cfg.preview_mode, cfg.language, active)
    };

    SWITCHER_ACTIVE.store(if is_active { 1 } else { 0 }, Ordering::Release);
    execute_effects(effects, preview_mode, language);
}

#[unsafe(no_mangle)]
pub extern "C" fn wintab_rust_on_window_focused(window_id: u32, pid: i32) {
    let (effects, preview_mode, language) = {
        let mut guard = state().lock().unwrap();
        let cfg = guard.config.clone();
        let effects = guard.engine.on_window_focused(window_id, pid, &cfg);
        (effects, cfg.preview_mode, cfg.language)
    };
    execute_effects(effects, preview_mode, language);
}

#[unsafe(no_mangle)]
pub extern "C" fn wintab_rust_on_app_terminated(pid: i32) {
    let (effects, preview_mode, language, is_active) = {
        let mut guard = state().lock().unwrap();
        let cfg = guard.config.clone();
        let effects = guard.engine.on_app_terminated(pid, &cfg);
        (effects, cfg.preview_mode, cfg.language, guard.engine.active)
    };
    SWITCHER_ACTIVE.store(if is_active { 1 } else { 0 }, Ordering::Release);
    execute_effects(effects, preview_mode, language);
}

#[unsafe(no_mangle)]
pub extern "C" fn wintab_rust_on_windows_snapshot(
    items: *const WinTabNativeWindow,
    count: usize,
    active_space_id: u64,
    frontmost_pid: i32,
) {
    let mut raw = Vec::with_capacity(count);
    if !items.is_null() && count > 0 {
        let slice = unsafe { std::slice::from_raw_parts(items, count) };
        for w in slice {
            raw.push(WindowInfo {
                window_id: w.window_id,
                pid: w.pid,
                z_order: w.z_order,
                space_id: w.space_id,
                x: w.x,
                y: w.y,
                width: w.width,
                height: w.height,
                is_minimized: w.is_minimized != 0,
                is_hidden: w.is_hidden != 0,
                is_fullscreen: w.is_fullscreen != 0,
                is_on_current_space: w.is_on_current_space != 0,
                is_focused: w.is_focused != 0,
                app_name: cstr_to_string(w.app_name),
                window_title: cstr_to_string(w.window_title),
                bundle_id: cstr_to_string(w.bundle_id),
            });
        }
    }

    let front_opt = if frontmost_pid > 0 {
        Some(frontmost_pid)
    } else {
        None
    };

    let (effects, preview_mode, language) = {
        let mut guard = state().lock().unwrap();
        let pm = guard.config.preview_mode;
        let lang = guard.config.language;
        let effects = guard
            .engine
            .on_windows_snapshot(raw, active_space_id, front_opt);
        (effects, pm, lang)
    };
    execute_effects(effects, preview_mode, language);
}

#[unsafe(no_mangle)]
pub extern "C" fn wintab_rust_on_menu_action(action: i32, value: i32) {
    let mut should_clear_cache = false;
    let mut open_pane: Option<i32> = None;
    let mut rebuild_tap = false;
    let mut toggle_login: Option<bool> = None;

    {
        let mut guard = state().lock().unwrap();
        match action {
            1 => {
                guard.config.shortcut_mode = ShortcutMode::from_i32(value);
                SHORTCUT_MODE.store(guard.config.shortcut_mode as i32, Ordering::Release);
                let _ = guard.config.save();
            }
            2 => {
                guard.config.preview_mode = PreviewMode::from_i32(value);
                if guard.config.preview_mode == PreviewMode::NoScreenRecording {
                    should_clear_cache = true;
                }
                let _ = guard.config.save();
            }
            3 => {
                guard.config.space_scope = SpaceScope::from_i32(value);
                let _ = guard.config.save();
            }
            4 => {
                guard.config.show_minimized = !guard.config.show_minimized;
                let _ = guard.config.save();
            }
            5 => {
                let next = !guard.config.launch_at_login;
                toggle_login = Some(next);
            }
            6 => {
                guard.ax_granted = unsafe { wintab_macos_check_accessibility(0) };
                guard.sr_granted = unsafe { wintab_macos_check_screen_recording(0) };
            }
            7 => open_pane = Some(0),
            8 => open_pane = Some(1),
            9 => should_clear_cache = true,
            10 => rebuild_tap = true,
            11 => {
                guard.config.language = Language::from_i32(value);
                let _ = guard.config.save();
            }
            _ => {}
        }
        if toggle_login.is_none() {
            push_menu_state(&guard);
        }
    }

    if let Some(next_login) = toggle_login {
        let ok = unsafe { wintab_macos_set_launch_at_login(if next_login { 1 } else { 0 }) };
        let mut guard = state().lock().unwrap();
        if ok != 0 {
            guard.config.launch_at_login = next_login;
            let _ = guard.config.save();
        }
        push_menu_state(&guard);
    }
    if should_clear_cache {
        unsafe { wintab_macos_clear_thumbnail_cache() };
    }
    if let Some(pane) = open_pane {
        unsafe { wintab_macos_open_privacy_pane(pane) };
    }
    if rebuild_tap {
        unsafe { wintab_macos_rebuild_event_tap() };
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn wintab_rust_on_watchdog_tick(
    tap_healthy: i32,
    ax_granted: i32,
    sr_granted: i32,
) {
    let mut guard = state().lock().unwrap();
    let changed = guard.tap_healthy != tap_healthy
        || guard.ax_granted != ax_granted
        || guard.sr_granted != sr_granted;
    guard.tap_healthy = tap_healthy;
    guard.ax_granted = ax_granted;
    guard.sr_granted = sr_granted;
    if changed {
        push_menu_state(&guard);
    }
}
