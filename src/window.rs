use std::collections::{HashMap, HashSet};

use crate::config::SpaceScope;

const MIN_WINDOW_WIDTH: i32 = 80;
const MIN_WINDOW_HEIGHT: i32 = 60;

const IGNORED_BUNDLE_IDS: &[&str] = &[
    "com.wintab.app",
    "com.apple.dock",
    "com.apple.WindowManager",
    "com.apple.controlcenter",
    "com.apple.notificationcenterui",
    "com.apple.Spotlight",
    "com.apple.systemuiserver",
    "com.apple.loginwindow",
    "com.apple.WallpaperAgent",
    "com.apple.ScreenSaver.Engine",
    "com.apple.universalcontrol",
    "com.apple.TextInputMenuAgent",
];

const IGNORED_APP_NAMES: &[&str] = &[
    "WinTab",
    "Window Server",
    "Dock",
    "Control Center",
    "Notification Center",
    "Spotlight",
    "SystemUIServer",
    "Wallpaper",
    "AutoFill",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowInfo {
    pub window_id: u32,
    pub pid: i32,
    pub z_order: i32,
    pub space_id: u64,
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
    pub is_minimized: bool,
    pub is_hidden: bool,
    pub is_fullscreen: bool,
    pub is_on_current_space: bool,
    pub is_focused: bool,
    pub app_name: String,
    pub window_title: String,
    pub bundle_id: String,
}

impl WindowInfo {
    pub fn is_eligible(&self) -> bool {
        if self.window_id == 0 || self.pid <= 0 {
            return false;
        }
        if !self.is_minimized && (self.width < MIN_WINDOW_WIDTH || self.height < MIN_WINDOW_HEIGHT)
        {
            return false;
        }
        if IGNORED_BUNDLE_IDS.iter().any(|b| *b == self.bundle_id) {
            return false;
        }
        if IGNORED_APP_NAMES.iter().any(|n| *n == self.app_name) {
            return false;
        }
        if self.app_name.is_empty() && self.window_title.is_empty() {
            return false;
        }
        true
    }

    pub fn display_title(&self) -> String {
        let trimmed = self.window_title.trim();
        if !trimmed.is_empty() {
            trimmed.to_string()
        } else if !self.app_name.trim().is_empty() {
            self.app_name.trim().to_string()
        } else {
            format!("Window #{}", self.window_id)
        }
    }
}

#[derive(Debug, Default)]
pub struct WindowRegistry {
    windows: Vec<WindowInfo>,
    mru_rank: HashMap<u32, u64>,
    mru_clock: u64,
    last_focused_window: Option<u32>,
    last_focused_pid: Option<i32>,
    frontmost_pid: Option<i32>,
    active_space_id: u64,
}

impl WindowRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    /// Record a window becoming focused. Returns the previously focused window ID
    /// (if different) so the capture engine can take a single-shot outgoing snapshot.
    pub fn record_focus(&mut self, window_id: u32, pid: i32) -> Option<u32> {
        if window_id == 0 {
            return None;
        }
        let outgoing = match self.last_focused_window {
            Some(prev) if prev != window_id => Some(prev),
            _ => None,
        };
        self.mru_clock = self.mru_clock.saturating_add(1);
        self.mru_rank.insert(window_id, self.mru_clock);
        self.last_focused_window = Some(window_id);
        self.last_focused_pid = Some(pid);

        for w in &mut self.windows {
            w.is_focused = w.window_id == window_id;
        }
        outgoing
    }

    pub fn current_focused_pid(&self) -> Option<i32> {
        self.frontmost_pid
            .or_else(|| self.windows.iter().find(|w| w.is_focused).map(|w| w.pid))
            .or(self.last_focused_pid)
    }

    pub fn frontmost_pid(&self) -> Option<i32> {
        self.frontmost_pid
    }

    pub fn remove_app(&mut self, pid: i32) {
        let removed_ids: HashSet<u32> = self
            .windows
            .iter()
            .filter(|w| w.pid == pid)
            .map(|w| w.window_id)
            .collect();
        self.windows.retain(|w| w.pid != pid);
        for id in &removed_ids {
            self.mru_rank.remove(id);
            if self.last_focused_window == Some(*id) {
                self.last_focused_window = None;
            }
        }
    }

    pub fn remove_window(&mut self, window_id: u32) {
        self.windows.retain(|w| w.window_id != window_id);
        self.mru_rank.remove(&window_id);
        if self.last_focused_window == Some(window_id) {
            self.last_focused_window = None;
        }
    }

    /// Replaces the current window table with a fresh deduplicated snapshot,
    /// preserving MRU timestamps and pruning closed windows.
    /// Returns the list of currently alive window IDs.
    pub fn update_snapshot(
        &mut self,
        raw: Vec<WindowInfo>,
        active_space_id: u64,
        frontmost_pid: Option<i32>,
    ) -> Vec<u32> {
        self.active_space_id = active_space_id;
        if let Some(pid) = frontmost_pid {
            if pid > 0 {
                self.frontmost_pid = Some(pid);
            }
        }

        // Preserve previously known non-empty titles if a fast-sync snapshot couldn't read AX title yet.
        let prev_titles: HashMap<u32, String> = self
            .windows
            .iter()
            .filter(|w| !w.window_title.trim().is_empty())
            .map(|w| (w.window_id, w.window_title.clone()))
            .collect();

        let mut seen = HashSet::with_capacity(raw.len());
        let mut cleaned = Vec::with_capacity(raw.len());
        let mut focused_from_snapshot: Option<(u32, i32)> = None;

        for mut w in raw {
            if !seen.insert(w.window_id) {
                continue;
            }
            if w.window_title.trim().is_empty() {
                if let Some(old_title) = prev_titles.get(&w.window_id) {
                    w.window_title = old_title.clone();
                }
            }
            if !w.is_eligible() {
                continue;
            }
            if w.is_focused && focused_from_snapshot.is_none() {
                focused_from_snapshot = Some((w.window_id, w.pid));
            }
            cleaned.push(w);
        }

        // Prune MRU entries for closed windows to prevent unbounded growth.
        self.mru_rank.retain(|wid, _| seen.contains(wid));

        if let Some((fid, fpid)) = focused_from_snapshot {
            if self.last_focused_window != Some(fid) {
                self.mru_clock = self.mru_clock.saturating_add(1);
                self.mru_rank.insert(fid, self.mru_clock);
                self.last_focused_window = Some(fid);
                self.last_focused_pid = Some(fpid);
            }
        }

        let live_ids: Vec<u32> = cleaned.iter().map(|w| w.window_id).collect();
        self.windows = cleaned;
        live_ids
    }

    /// Returns filtered windows ordered by true MRU (active window first, then most recently used,
    /// then WindowServer Z-order for unseen windows, with never-focused minimized windows last).
    pub fn ordered_windows(
        &self,
        space_scope: SpaceScope,
        show_minimized: bool,
        same_app_pid: Option<i32>,
    ) -> Vec<WindowInfo> {
        let mut out: Vec<WindowInfo> = self
            .windows
            .iter()
            .filter(|w| {
                if !show_minimized && w.is_minimized {
                    return false;
                }
                if space_scope == SpaceScope::Current && !w.is_on_current_space && !w.is_minimized {
                    return false;
                }
                if let Some(pid) = same_app_pid {
                    if w.pid != pid {
                        return false;
                    }
                }
                true
            })
            .cloned()
            .collect();

        out.sort_by(|a, b| {
            let a_focused = a.is_focused || self.last_focused_window == Some(a.window_id);
            let b_focused = b.is_focused || self.last_focused_window == Some(b.window_id);
            if a_focused != b_focused {
                return b_focused.cmp(&a_focused);
            }

            let a_mru = self.mru_rank.get(&a.window_id).copied().unwrap_or(0);
            let b_mru = self.mru_rank.get(&b.window_id).copied().unwrap_or(0);

            // Both have MRU history: higher MRU rank comes first.
            if a_mru != b_mru {
                return b_mru.cmp(&a_mru);
            }

            // Unseen windows: active/visible windows come before minimized/hidden ones.
            let a_deprioritized = a.is_minimized || a.is_hidden;
            let b_deprioritized = b.is_minimized || b.is_hidden;
            if a_deprioritized != b_deprioritized {
                return a_deprioritized.cmp(&b_deprioritized);
            }

            // Tie-break by WindowServer front-to-back Z-order, then stable window_id.
            a.z_order
                .cmp(&b.z_order)
                .then_with(|| a.window_id.cmp(&b.window_id))
        });

        out
    }

    pub fn live_window_ids(&self) -> Vec<u32> {
        self.windows.iter().map(|w| w.window_id).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_win(id: u32, pid: i32, z: i32, app: &str, title: &str) -> WindowInfo {
        WindowInfo {
            window_id: id,
            pid,
            z_order: z,
            space_id: 1,
            x: 0,
            y: 0,
            width: 1200,
            height: 800,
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
    fn mru_ordering_and_outgoing_detection() {
        let mut reg = WindowRegistry::new();
        reg.update_snapshot(
            vec![
                mk_win(10, 100, 0, "Safari", "Docs"),
                mk_win(20, 200, 1, "Terminal", "zsh"),
                mk_win(30, 300, 2, "Code", "main.rs"),
            ],
            1,
            None,
        );

        assert_eq!(reg.record_focus(10, 100), None);
        assert_eq!(reg.record_focus(30, 300), Some(10));
        assert_eq!(reg.record_focus(20, 200), Some(30));

        let ordered = reg.ordered_windows(SpaceScope::All, true, None);
        let ids: Vec<u32> = ordered.iter().map(|w| w.window_id).collect();
        assert_eq!(ids, vec![20, 30, 10]);
    }

    #[test]
    fn filters_ghosts_spaces_and_minimized() {
        let mut reg = WindowRegistry::new();
        let mut tiny = mk_win(1, 10, 0, "Helper", "tiny");
        tiny.width = 20;
        tiny.height = 20;

        let mut dock = mk_win(2, 11, 1, "Dock", "Dock");
        dock.bundle_id = "com.apple.dock".to_string();

        let mut other_space = mk_win(3, 12, 2, "Slack", "general");
        other_space.is_on_current_space = false;

        let mut minimized = mk_win(4, 13, 3, "Notes", "ideas");
        minimized.is_minimized = true;

        let normal = mk_win(5, 14, 4, "Chrome", "GitHub");

        reg.update_snapshot(vec![tiny, dock, other_space, minimized, normal], 1, None);

        let all = reg.ordered_windows(SpaceScope::All, true, None);
        assert_eq!(
            all.iter().map(|w| w.window_id).collect::<Vec<_>>(),
            vec![3, 5, 4]
        );

        let current_no_min = reg.ordered_windows(SpaceScope::Current, false, None);
        assert_eq!(
            current_no_min
                .iter()
                .map(|w| w.window_id)
                .collect::<Vec<_>>(),
            vec![5]
        );
    }

    #[test]
    fn preserves_known_titles_during_fast_sync() {
        let mut reg = WindowRegistry::new();
        reg.update_snapshot(vec![mk_win(77, 500, 0, "Safari", "My Important Tab")], 1, None);
        reg.update_snapshot(vec![mk_win(77, 500, 0, "Safari", "")], 1, None);
        let ordered = reg.ordered_windows(SpaceScope::All, true, None);
        assert_eq!(ordered[0].window_title, "My Important Tab");
    }
}
