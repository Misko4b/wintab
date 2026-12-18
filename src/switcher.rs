use crate::config::{Config, Language, PreviewMode};
use crate::window::{WindowInfo, WindowRegistry};

/// Delay before visually showing the overlay on initial Cmd+Tab press.
/// If Cmd is released faster than this (quick 5–65ms toggle), the window switches
/// instantaneously (< 3 ms) with zero UI flash or capture overhead!
pub const FAST_SWITCH_OVERLAY_DELAY_MS: i32 = 70;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InputEvent {
    TriggerNext,
    TriggerPrev,
    TriggerSameAppNext,
    TriggerSameAppPrev,
    ArrowLeft,
    ArrowRight,
    ArrowUp,
    ArrowDown,
    Escape,
    Commit,
    ModifierReleased,
    CloseWindow,
    QuitApp,
    MinimizeWindow,
    FullscreenWindow,
    HideApp,
    Number(usize),
    MouseHover(usize),
    MouseClick(usize),
    MouseClose(usize),
    MouseMinimize(usize),
    MouseFullscreen(usize),
    MouseQuit(usize),
    ScrollNext,
    ScrollPrev,
    RevealOverlayNow(i32),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SwitcherEffect {
    ScheduleOverlayReveal {
        delay_ms: i32,
        token: i32,
    },
    CancelOverlayReveal,
    ShowOverlay {
        items: Vec<WindowInfo>,
        columns: usize,
        selected_index: usize,
        header_hint: String,
    },
    UpdateSelection(usize),
    HideOverlay,
    FocusWindow {
        window_id: u32,
        pid: i32,
    },
    CloseWindow {
        window_id: u32,
        pid: i32,
    },
    ToggleMinimize {
        window_id: u32,
        pid: i32,
    },
    ToggleFullscreen {
        window_id: u32,
        pid: i32,
    },
    ToggleHideApp {
        pid: i32,
    },
    QuitApp {
        pid: i32,
    },
    CaptureThumbnails(Vec<u32>),
    CaptureSingleBackground(u32),
    EvictThumbnailsExcept(Vec<u32>),
}

#[derive(Debug)]
pub struct SwitcherEngine {
    pub registry: WindowRegistry,
    pub active: bool,
    pub overlay_visible: bool,
    pub reveal_token: i32,
    pub items: Vec<WindowInfo>,
    pub selected: usize,
    pub columns: usize,
    pub same_app_pid: Option<i32>,
}

impl SwitcherEngine {
    pub fn new() -> Self {
        Self {
            registry: WindowRegistry::new(),
            active: false,
            overlay_visible: false,
            reveal_token: 0,
            items: Vec::new(),
            selected: 0,
            columns: 1,
            same_app_pid: None,
        }
    }

    /// Balanced row distribution — eliminates lonely 1-card orphan rows!
    /// 1..5 -> 1 row; 6..14 -> 2 balanced rows (e.g. 11 -> 6+5, 12 -> 6+6, 13 -> 7+6);
    /// 15..21 -> 3 balanced rows; 22+ -> ceil(N/7) balanced rows.
    pub fn compute_rows(count: usize) -> usize {
        match count {
            0..=5 => 1,
            6..=14 => 2,
            15..=21 => 3,
            _ => count.div_ceil(7),
        }
    }

    pub fn compute_columns(count: usize) -> usize {
        if count == 0 {
            return 1;
        }
        let rows = Self::compute_rows(count);
        count.div_ceil(rows)
    }

    /// Returns (start_index, len) for balanced row `r` out of `rows` total rows.
    fn balanced_row_span(count: usize, rows: usize, r: usize) -> (usize, usize) {
        let base = count / rows;
        let extra = count % rows;
        let len = base + usize::from(r < extra);
        let start = r * base + r.min(extra);
        (start, len)
    }

    pub fn on_window_focused(
        &mut self,
        window_id: u32,
        pid: i32,
        config: &Config,
    ) -> Vec<SwitcherEffect> {
        let outgoing = self.registry.record_focus(window_id, pid);
        let mut effects = Vec::new();
        if config.preview_mode == PreviewMode::OnDemand {
            if let Some(prev_id) = outgoing {
                effects.push(SwitcherEffect::CaptureSingleBackground(prev_id));
            }
        }
        effects
    }

    pub fn on_app_terminated(&mut self, pid: i32, config: &Config) -> Vec<SwitcherEffect> {
        self.registry.remove_app(pid);
        let mut effects = vec![SwitcherEffect::EvictThumbnailsExcept(
            self.registry.live_window_ids(),
        )];
        if self.active {
            self.items.retain(|w| w.pid != pid);
            self.reconcile_active_overlay(config, &mut effects);
        }
        effects
    }

    pub fn on_windows_snapshot(
        &mut self,
        raw: Vec<WindowInfo>,
        active_space_id: u64,
        frontmost_pid: Option<i32>,
    ) -> Vec<SwitcherEffect> {
        let live_ids = self
            .registry
            .update_snapshot(raw, active_space_id, frontmost_pid);
        vec![SwitcherEffect::EvictThumbnailsExcept(live_ids)]
    }

    pub fn handle_input(&mut self, event: InputEvent, config: &Config) -> Vec<SwitcherEffect> {
        match event {
            InputEvent::TriggerNext => self.open_or_step(false, None, config),
            InputEvent::TriggerPrev => self.open_or_step(true, None, config),
            InputEvent::TriggerSameAppNext => {
                let pid = self.registry.current_focused_pid();
                self.open_or_step(false, pid, config)
            }
            InputEvent::TriggerSameAppPrev => {
                let pid = self.registry.current_focused_pid();
                self.open_or_step(true, pid, config)
            }
            InputEvent::RevealOverlayNow(token) => {
                if self.active && !self.overlay_visible && token == self.reveal_token {
                    self.reveal_overlay_now(config)
                } else {
                    Vec::new()
                }
            }
            InputEvent::ArrowLeft => self.step_linear_and_reveal(-1, config),
            InputEvent::ArrowRight => self.step_linear_and_reveal(1, config),
            InputEvent::ArrowUp => self.step_vertical_and_reveal(-1, config),
            InputEvent::ArrowDown => self.step_vertical_and_reveal(1, config),
            InputEvent::ScrollNext => self.step_linear_and_reveal(1, config),
            InputEvent::ScrollPrev => self.step_linear_and_reveal(-1, config),
            InputEvent::Escape => self.cancel(),
            InputEvent::Commit | InputEvent::ModifierReleased => self.commit(config),
            InputEvent::Number(idx) => {
                if self.active && idx < self.items.len() {
                    self.selected = idx;
                    self.commit(config)
                } else {
                    Vec::new()
                }
            }
            InputEvent::MouseHover(idx) => {
                if self.active && self.overlay_visible && idx < self.items.len() && idx != self.selected {
                    self.selected = idx;
                    vec![SwitcherEffect::UpdateSelection(idx)]
                } else {
                    Vec::new()
                }
            }
            InputEvent::MouseClick(idx) => {
                if self.active && idx < self.items.len() {
                    self.selected = idx;
                    self.commit(config)
                } else {
                    Vec::new()
                }
            }
            InputEvent::MouseClose(idx) => self.close_at_index(idx, config),
            InputEvent::MouseMinimize(idx) => self.minimize_at_index(idx, config),
            InputEvent::MouseFullscreen(idx) => self.fullscreen_at_index(idx, config),
            InputEvent::MouseQuit(idx) => self.quit_app_at_index(idx, config),
            InputEvent::CloseWindow => {
                if self.active {
                    self.close_at_index(self.selected, config)
                } else {
                    Vec::new()
                }
            }
            InputEvent::MinimizeWindow => {
                if self.active {
                    self.minimize_at_index(self.selected, config)
                } else {
                    Vec::new()
                }
            }
            InputEvent::FullscreenWindow => {
                if self.active {
                    self.fullscreen_at_index(self.selected, config)
                } else {
                    Vec::new()
                }
            }
            InputEvent::QuitApp => {
                if self.active {
                    self.quit_app_at_index(self.selected, config)
                } else {
                    Vec::new()
                }
            }
            InputEvent::HideApp => {
                if !self.active || self.items.is_empty() {
                    return Vec::new();
                }
                let pid = self.items[self.selected].pid;
                for w in &mut self.items {
                    if w.pid == pid {
                        w.is_hidden = !w.is_hidden;
                    }
                }
                let mut effects = vec![SwitcherEffect::ToggleHideApp { pid }];
                self.reconcile_active_overlay(config, &mut effects);
                effects
            }
        }
    }

    fn open_with_current_registry(
        &mut self,
        reverse: bool,
        same_app_pid: Option<i32>,
        config: &Config,
    ) -> Vec<SwitcherEffect> {
        let mut items =
            self.registry
                .ordered_windows(config.space_scope, config.show_minimized, same_app_pid);

        let effective_same_app = if same_app_pid.is_some() && items.is_empty() {
            items = self
                .registry
                .ordered_windows(config.space_scope, config.show_minimized, None);
            None
        } else {
            same_app_pid
        };

        if items.is_empty() {
            self.active = false;
            self.overlay_visible = false;
            return Vec::new();
        }

        // Normally index 0 is the currently active window, so Cmd+Tab selects index 1 (previous window).
        // Safety net for fullscreen / SpaceScope::Current edge cases: if the actual frontmost app is
        // NOT represented at items[0] (and items[0] is not focused), then items[0] is ALREADY a
        // different window — select index 0 so quick Cmd+Tab switches directly to the previous window
        // instead of skipping over it!
        let front_represented_at_zero = match self.registry.frontmost_pid() {
            Some(fpid) => items[0].is_focused || items[0].pid == fpid,
            None => true,
        };

        let selected = if items.len() == 1 {
            0
        } else if reverse {
            items.len() - 1
        } else if !front_represented_at_zero {
            0
        } else {
            1
        };

        self.active = true;
        self.overlay_visible = false;
        self.reveal_token = self.reveal_token.wrapping_add(1);
        self.same_app_pid = effective_same_app;
        self.columns = Self::compute_columns(items.len());
        self.selected = selected;
        self.items = items;

        // Defer overlay drawing by 70ms: ultra-fast Cmd+Tab taps (<70ms) switch instantly
        // with zero UI flash, while holding Cmd+Tab (or tapping Tab twice) reveals immediately.
        vec![SwitcherEffect::ScheduleOverlayReveal {
            delay_ms: FAST_SWITCH_OVERLAY_DELAY_MS,
            token: self.reveal_token,
        }]
    }

    fn reveal_overlay_now(&mut self, config: &Config) -> Vec<SwitcherEffect> {
        if !self.active || self.items.is_empty() {
            return Vec::new();
        }
        self.overlay_visible = true;
        let header_hint = self.build_header_hint(config);
        let mut effects = vec![
            SwitcherEffect::CancelOverlayReveal,
            SwitcherEffect::ShowOverlay {
                items: self.items.clone(),
                columns: self.columns,
                selected_index: self.selected,
                header_hint,
            },
        ];

        if config.preview_mode == PreviewMode::OnDemand {
            let ids: Vec<u32> = self.items.iter().map(|w| w.window_id).collect();
            effects.push(SwitcherEffect::CaptureThumbnails(ids));
        }
        effects
    }

    fn open_or_step(
        &mut self,
        reverse: bool,
        same_app_pid: Option<i32>,
        config: &Config,
    ) -> Vec<SwitcherEffect> {
        if !self.active {
            return self.open_with_current_registry(reverse, same_app_pid, config);
        }
        if same_app_pid.is_some() && self.same_app_pid != same_app_pid {
            let mut fx = self.open_with_current_registry(reverse, same_app_pid, config);
            fx.extend(self.reveal_overlay_now(config));
            return fx;
        }
        self.step_linear_and_reveal(if reverse { -1 } else { 1 }, config)
    }

    fn step_linear_and_reveal(&mut self, delta: isize, config: &Config) -> Vec<SwitcherEffect> {
        if !self.active || self.items.is_empty() {
            return Vec::new();
        }
        let len = self.items.len() as isize;
        let next = (self.selected as isize + delta).rem_euclid(len) as usize;
        self.selected = next;
        if !self.overlay_visible {
            // Second tap during the 70ms fast-switch window immediately reveals the overlay!
            return self.reveal_overlay_now(config);
        }
        vec![SwitcherEffect::UpdateSelection(next)]
    }

    fn step_vertical_and_reveal(
        &mut self,
        row_delta: isize,
        config: &Config,
    ) -> Vec<SwitcherEffect> {
        if !self.active || self.items.is_empty() {
            return Vec::new();
        }
        let len = self.items.len();
        let rows = Self::compute_rows(len);
        if rows <= 1 {
            return if !self.overlay_visible {
                self.reveal_overlay_now(config)
            } else {
                Vec::new()
            };
        }

        // Find current (row, col) in balanced row layout
        let mut cur_row = 0;
        let mut cur_col = 0;
        for r in 0..rows {
            let (start, rlen) = Self::balanced_row_span(len, rows, r);
            if self.selected >= start && self.selected < start + rlen {
                cur_row = r;
                cur_col = self.selected - start;
                break;
            }
        }
        let target_row = (cur_row as isize + row_delta).rem_euclid(rows as isize) as usize;
        let (t_start, t_len) = Self::balanced_row_span(len, rows, target_row);
        let next = t_start + cur_col.min(t_len.saturating_sub(1));

        self.selected = next;
        if !self.overlay_visible {
            return self.reveal_overlay_now(config);
        }
        vec![SwitcherEffect::UpdateSelection(next)]
    }

    fn quit_app_at_index(&mut self, idx: usize, config: &Config) -> Vec<SwitcherEffect> {
        if !self.active || idx >= self.items.len() {
            return Vec::new();
        }
        let pid = self.items[idx].pid;
        self.registry.remove_app(pid);
        self.items.retain(|w| w.pid != pid);
        let mut effects = vec![SwitcherEffect::QuitApp { pid }];
        self.reconcile_active_overlay(config, &mut effects);
        effects
    }

    fn close_at_index(&mut self, idx: usize, config: &Config) -> Vec<SwitcherEffect> {
        if !self.active || idx >= self.items.len() {
            return Vec::new();
        }
        let target = self.items.remove(idx);
        self.registry.remove_window(target.window_id);
        let mut effects = vec![SwitcherEffect::CloseWindow {
            window_id: target.window_id,
            pid: target.pid,
        }];
        self.reconcile_active_overlay(config, &mut effects);
        effects
    }

    fn minimize_at_index(&mut self, idx: usize, config: &Config) -> Vec<SwitcherEffect> {
        if !self.active || idx >= self.items.len() {
            return Vec::new();
        }
        let item = &mut self.items[idx];
        item.is_minimized = !item.is_minimized;
        let (wid, pid) = (item.window_id, item.pid);
        let mut effects = vec![SwitcherEffect::ToggleMinimize {
            window_id: wid,
            pid,
        }];
        self.reconcile_active_overlay(config, &mut effects);
        effects
    }

    fn fullscreen_at_index(&mut self, idx: usize, config: &Config) -> Vec<SwitcherEffect> {
        if !self.active || idx >= self.items.len() {
            return Vec::new();
        }
        let item = &mut self.items[idx];
        item.is_fullscreen = !item.is_fullscreen;
        let (wid, pid) = (item.window_id, item.pid);
        let mut effects = vec![SwitcherEffect::ToggleFullscreen {
            window_id: wid,
            pid,
        }];
        self.reconcile_active_overlay(config, &mut effects);
        effects
    }

    fn reconcile_active_overlay(&mut self, config: &Config, effects: &mut Vec<SwitcherEffect>) {
        if self.items.is_empty() {
            self.active = false;
            self.overlay_visible = false;
            self.selected = 0;
            self.same_app_pid = None;
            effects.push(SwitcherEffect::CancelOverlayReveal);
            effects.push(SwitcherEffect::HideOverlay);
            return;
        }
        if self.selected >= self.items.len() {
            self.selected = self.items.len() - 1;
        }
        self.columns = Self::compute_columns(self.items.len());
        self.overlay_visible = true;
        effects.push(SwitcherEffect::CancelOverlayReveal);
        effects.push(SwitcherEffect::ShowOverlay {
            items: self.items.clone(),
            columns: self.columns,
            selected_index: self.selected,
            header_hint: self.build_header_hint(config),
        });
    }

    fn commit(&mut self, config: &Config) -> Vec<SwitcherEffect> {
        if !self.active {
            return Vec::new();
        }
        let was_visible = self.overlay_visible;
        self.active = false;
        self.overlay_visible = false;
        self.reveal_token = self.reveal_token.wrapping_add(1);
        let chosen = self.items.get(self.selected).cloned();
        self.items.clear();
        self.selected = 0;
        self.same_app_pid = None;

        let mut effects = vec![SwitcherEffect::CancelOverlayReveal];
        if was_visible {
            effects.push(SwitcherEffect::HideOverlay);
        }
        if let Some(win) = chosen {
            let outgoing = self.registry.record_focus(win.window_id, win.pid);
            effects.push(SwitcherEffect::FocusWindow {
                window_id: win.window_id,
                pid: win.pid,
            });
            if config.preview_mode == PreviewMode::OnDemand {
                if let Some(prev_id) = outgoing {
                    effects.push(SwitcherEffect::CaptureSingleBackground(prev_id));
                }
            }
        }
        effects
    }

    fn cancel(&mut self) -> Vec<SwitcherEffect> {
        if !self.active {
            return Vec::new();
        }
        let was_visible = self.overlay_visible;
        self.active = false;
        self.overlay_visible = false;
        self.reveal_token = self.reveal_token.wrapping_add(1);
        self.items.clear();
        self.selected = 0;
        self.same_app_pid = None;

        let mut effects = vec![SwitcherEffect::CancelOverlayReveal];
        if was_visible {
            effects.push(SwitcherEffect::HideOverlay);
        }
        effects
    }

    fn build_header_hint(&self, config: &Config) -> String {
        match config.language {
            Language::En => {
                "W close  ·  M minimize  ·  F fullscreen  ·  Q quit (⌘Q)  ·  1-9 jump  ·  Esc cancel"
                    .to_string()
            }
            Language::Ru => {
                "W закрыть  ·  M свернуть  ·  F экран  ·  Q выйти (⌘Q)  ·  1-9 переход  ·  Esc отмена"
                    .to_string()
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_win(id: u32, pid: i32, app: &str, title: &str) -> WindowInfo {
        WindowInfo {
            window_id: id,
            pid,
            z_order: id as i32,
            space_id: 1,
            x: 0,
            y: 0,
            width: 1000,
            height: 700,
            is_minimized: false,
            is_hidden: false,
            is_fullscreen: false,
            is_on_current_space: true,
            is_focused: false,
            app_name: app.to_string(),
            window_title: title.to_string(),
            bundle_id: format!("com.test.{}", app.to_lowercase()),
        }
    }

    #[test]
    fn fast_cmd_tab_switches_instantly_without_flashing_overlay() {
        let cfg = Config::default();
        let mut engine = SwitcherEngine::new();
        engine.on_windows_snapshot(
            vec![
                mk_win(1, 10, "Chrome", "Tab 1"),
                mk_win(2, 20, "Terminal", "Shell"),
                mk_win(3, 30, "Code", "Editor"),
            ],
            1,
            None,
        );
        engine.on_window_focused(1, 10, &cfg);
        engine.on_window_focused(2, 20, &cfg);

        // Press Cmd+Tab -> schedules deferred reveal, does NOT show overlay yet
        let fx1 = engine.handle_input(InputEvent::TriggerNext, &cfg);
        assert!(engine.active);
        assert!(!engine.overlay_visible);
        assert_eq!(engine.selected, 1);
        assert_eq!(engine.items[1].window_id, 1);
        assert!(matches!(fx1[0], SwitcherEffect::ScheduleOverlayReveal { .. }));

        // Release Cmd 10ms later -> cancels reveal, switches immediately without HideOverlay/ShowOverlay!
        let fx2 = engine.handle_input(InputEvent::ModifierReleased, &cfg);
        assert!(!engine.active);
        assert!(fx2.contains(&SwitcherEffect::CancelOverlayReveal));
        assert!(!fx2.contains(&SwitcherEffect::HideOverlay));
        assert!(fx2.contains(&SwitcherEffect::FocusWindow {
            window_id: 1,
            pid: 10
        }));

        // Next quick Cmd+Tab toggles right back to window 2!
        engine.handle_input(InputEvent::TriggerNext, &cfg);
        assert_eq!(engine.items[0].window_id, 1);
        assert_eq!(engine.items[1].window_id, 2);
        let fx3 = engine.handle_input(InputEvent::ModifierReleased, &cfg);
        assert!(fx3.contains(&SwitcherEffect::FocusWindow {
            window_id: 2,
            pid: 20
        }));
    }

    #[test]
    fn second_tab_or_timer_reveals_overlay_immediately() {
        let cfg = Config::default();
        let mut engine = SwitcherEngine::new();
        engine.on_windows_snapshot(
            vec![
                mk_win(1, 10, "A", "1"),
                mk_win(2, 20, "B", "2"),
                mk_win(3, 30, "C", "3"),
            ],
            1,
            None,
        );
        let fx1 = engine.handle_input(InputEvent::TriggerNext, &cfg);
        let token = match fx1[0] {
            SwitcherEffect::ScheduleOverlayReveal { token, .. } => token,
            _ => panic!("expected ScheduleOverlayReveal"),
        };
        assert!(!engine.overlay_visible);

        // Timer fires -> shows overlay + captures thumbnails
        let fx2 = engine.handle_input(InputEvent::RevealOverlayNow(token), &cfg);
        assert!(engine.overlay_visible);
        assert!(fx2
            .iter()
            .any(|e| matches!(e, SwitcherEffect::ShowOverlay { .. })));

        // Escape hides overlay cleanly
        let fx3 = engine.handle_input(InputEvent::Escape, &cfg);
        assert!(!engine.active);
        assert!(fx3.contains(&SwitcherEffect::HideOverlay));
    }

    #[test]
    fn grid_arrow_navigation_handles_balanced_rows_without_orphans() {
        let cfg = Config::default();
        let mut engine = SwitcherEngine::new();
        // 11 windows -> 2 balanced rows (6 + 5), NEVER 5 + 5 + 1!
        let wins = (1..=11)
            .map(|i| mk_win(i, i as i32 * 10, "App", &format!("Win {i}")))
            .collect();
        engine.on_windows_snapshot(wins, 1, None);
        engine.handle_input(InputEvent::TriggerNext, &cfg);
        assert_eq!(SwitcherEngine::compute_rows(11), 2);
        assert_eq!(engine.columns, 6);
        assert_eq!(engine.selected, 1);

        // Move to col 5 of row 0 (index 5)
        for _ in 0..4 {
            engine.handle_input(InputEvent::ArrowRight, &cfg);
        }
        assert!(engine.overlay_visible);
        assert_eq!(engine.selected, 5);

        // Down from col 5 -> row 1 has 5 items (indices 6..10), clamps cleanly to 10!
        engine.handle_input(InputEvent::ArrowDown, &cfg);
        assert_eq!(engine.selected, 10);

        // MouseQuit on index 0 quits app pid=10 and shrinks to 10 items (5+5)
        let fx_q = engine.handle_input(InputEvent::MouseQuit(0), &cfg);
        assert!(fx_q.contains(&SwitcherEffect::QuitApp { pid: 10 }));
        assert_eq!(engine.items.len(), 10);
        assert_eq!(engine.columns, 5);
    }

    #[test]
    fn traffic_light_actions_close_minimize_fullscreen() {
        let cfg = Config::default();
        let mut engine = SwitcherEngine::new();
        engine.on_windows_snapshot(
            vec![
                mk_win(1, 10, "Safari", "A"),
                mk_win(2, 20, "Notes", "B"),
                mk_win(3, 30, "Code", "C"),
            ],
            1,
            None,
        );
        engine.handle_input(InputEvent::TriggerPrev, &cfg);
        assert_eq!(engine.selected, 2);

        let fx_min = engine.handle_input(InputEvent::MouseMinimize(1), &cfg);
        assert!(fx_min.contains(&SwitcherEffect::ToggleMinimize {
            window_id: 2,
            pid: 20
        }));

        let fx_fs = engine.handle_input(InputEvent::MouseFullscreen(0), &cfg);
        assert!(fx_fs.contains(&SwitcherEffect::ToggleFullscreen {
            window_id: 1,
            pid: 10
        }));

        let fx_close = engine.handle_input(InputEvent::MouseClose(2), &cfg);
        assert!(fx_close.contains(&SwitcherEffect::CloseWindow {
            window_id: 3,
            pid: 30
        }));
        assert_eq!(engine.items.len(), 2);
        assert_eq!(engine.selected, 1);
    }

    #[test]
    fn number_key_jumps_and_commits_immediately() {
        let cfg = Config::default();
        let mut engine = SwitcherEngine::new();
        engine.on_windows_snapshot(
            vec![
                mk_win(10, 1, "A", "1"),
                mk_win(20, 2, "B", "2"),
                mk_win(30, 3, "C", "3"),
            ],
            1,
            None,
        );
        engine.handle_input(InputEvent::TriggerNext, &cfg);
        let fx = engine.handle_input(InputEvent::Number(2), &cfg);
        assert!(!engine.active);
        assert!(fx.contains(&SwitcherEffect::FocusWindow {
            window_id: 30,
            pid: 3
        }));
    }

    #[test]
    fn same_app_mode_cycles_only_active_app_windows() {
        let cfg = Config::default();
        let mut engine = SwitcherEngine::new();
        engine.on_windows_snapshot(
            vec![
                mk_win(101, 10, "Chrome", "Tab A"),
                mk_win(201, 20, "Terminal", "zsh"),
                mk_win(102, 10, "Chrome", "Tab B"),
            ],
            1,
            Some(10),
        );
        engine.on_window_focused(101, 10, &cfg);

        engine.handle_input(InputEvent::TriggerSameAppNext, &cfg);
        assert!(engine.active);
        assert_eq!(engine.items.len(), 2);
        assert!(engine.items.iter().all(|w| w.pid == 10));
        assert_eq!(engine.selected, 1);
        assert_eq!(engine.items[1].window_id, 102);
    }

    #[test]
    fn quit_app_removes_all_windows_of_that_app() {
        let cfg = Config::default();
        let mut engine = SwitcherEngine::new();
        engine.on_windows_snapshot(
            vec![
                mk_win(1, 10, "Chrome", "A"),
                mk_win(2, 10, "Chrome", "B"),
                mk_win(3, 20, "Code", "C"),
            ],
            1,
            None,
        );
        engine.handle_input(InputEvent::TriggerNext, &cfg);
        assert_eq!(engine.items[engine.selected].pid, 10);

        let fx = engine.handle_input(InputEvent::QuitApp, &cfg);
        assert!(fx.contains(&SwitcherEffect::QuitApp { pid: 10 }));
        assert!(engine.active);
        assert_eq!(engine.items.len(), 1);
        assert_eq!(engine.items[0].window_id, 3);
    }

    #[test]
    fn issue1_fullscreen_quick_cmd_tab_switches_back_to_previous_desktop_window() {
        let cfg = Config::default();
        let mut engine = SwitcherEngine::new();

        let mut desktop_prev = mk_win(100, 10, "Chrome", "Docs");
        desktop_prev.is_on_current_space = false;
        desktop_prev.space_id = 1;

        let mut desktop_older = mk_win(200, 20, "Code", "main.rs");
        desktop_older.is_on_current_space = false;
        desktop_older.space_id = 1;

        let mut game_fs = mk_win(500, 50, "Dota 2", "Dota 2");
        game_fs.is_fullscreen = true;
        game_fs.is_focused = true;
        game_fs.is_on_current_space = true;
        game_fs.space_id = 9;

        engine.on_windows_snapshot(
            vec![desktop_older.clone(), desktop_prev.clone(), game_fs.clone()],
            9,
            Some(50),
        );
        engine.on_window_focused(200, 20, &cfg);
        engine.on_window_focused(100, 10, &cfg);
        engine.on_window_focused(500, 50, &cfg);

        // Quick Cmd+Tab out of fullscreen game -> immediately targets Chrome (100), not older window!
        engine.handle_input(InputEvent::TriggerNext, &cfg);
        assert_eq!(engine.items[0].window_id, 500);
        assert_eq!(engine.selected, 1);
        let fx = engine.handle_input(InputEvent::ModifierReleased, &cfg);
        assert!(fx.contains(&SwitcherEffect::FocusWindow {
            window_id: 100,
            pid: 10
        }));
    }

    #[test]
    fn issue1_missing_frontmost_app_selects_index_zero_instead_of_skipping_previous() {
        let cfg = Config::default();
        let mut engine = SwitcherEngine::new();

        let mut prev = mk_win(100, 10, "Chrome", "Docs");
        prev.is_on_current_space = false;
        let mut older = mk_win(200, 20, "Code", "main.rs");
        older.is_on_current_space = false;

        engine.on_windows_snapshot(vec![older, prev], 9, Some(999));
        engine.on_window_focused(200, 20, &cfg);
        engine.on_window_focused(100, 10, &cfg);
        // Simulate an exclusive fullscreen app (pid 999) not appearing in the snapshot at all:
        engine.on_windows_snapshot(
            vec![
                mk_win(200, 20, "Code", "main.rs"),
                mk_win(100, 10, "Chrome", "Docs"),
            ],
            9,
            Some(999),
        );

        engine.handle_input(InputEvent::TriggerNext, &cfg);
        assert_eq!(engine.items[0].window_id, 100);
        assert_eq!(engine.selected, 0);
        let fx = engine.handle_input(InputEvent::ModifierReleased, &cfg);
        assert!(fx.contains(&SwitcherEffect::FocusWindow {
            window_id: 100,
            pid: 10
        }));
    }
}
