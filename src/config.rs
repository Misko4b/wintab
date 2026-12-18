use std::env;
use std::fs;
use std::path::PathBuf;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum ShortcutMode {
    CmdTab = 0,
    OptTab = 1,
    Both = 2,
}

impl ShortcutMode {
    pub fn from_i32(v: i32) -> Self {
        match v {
            1 => Self::OptTab,
            2 => Self::Both,
            _ => Self::CmdTab,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::CmdTab => "cmd_tab",
            Self::OptTab => "opt_tab",
            Self::Both => "both",
        }
    }

    pub fn from_str(s: &str) -> Self {
        match s.trim() {
            "opt_tab" => Self::OptTab,
            "both" => Self::Both,
            _ => Self::CmdTab,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum PreviewMode {
    OnDemand = 0,
    NoScreenRecording = 1,
}

impl PreviewMode {
    pub fn from_i32(v: i32) -> Self {
        match v {
            1 => Self::NoScreenRecording,
            _ => Self::OnDemand,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::OnDemand => "on_demand",
            Self::NoScreenRecording => "no_screen_recording",
        }
    }

    pub fn from_str(s: &str) -> Self {
        match s.trim() {
            "no_screen_recording" => Self::NoScreenRecording,
            _ => Self::OnDemand,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum SpaceScope {
    All = 0,
    Current = 1,
}

impl SpaceScope {
    pub fn from_i32(v: i32) -> Self {
        match v {
            1 => Self::Current,
            _ => Self::All,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::Current => "current",
        }
    }

    pub fn from_str(s: &str) -> Self {
        match s.trim() {
            "current" => Self::Current,
            _ => Self::All,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum Language {
    En = 0,
    Ru = 1,
}

impl Language {
    pub fn from_i32(v: i32) -> Self {
        match v {
            1 => Self::Ru,
            _ => Self::En,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::En => "en",
            Self::Ru => "ru",
        }
    }

    pub fn from_str(s: &str) -> Self {
        match s.trim() {
            "ru" => Self::Ru,
            _ => Self::En,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    pub shortcut_mode: ShortcutMode,
    pub preview_mode: PreviewMode,
    pub space_scope: SpaceScope,
    pub show_minimized: bool,
    pub launch_at_login: bool,
    pub language: Language,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            shortcut_mode: ShortcutMode::CmdTab,
            preview_mode: PreviewMode::OnDemand,
            space_scope: SpaceScope::All,
            show_minimized: true,
            launch_at_login: true,
            language: Language::En,
        }
    }
}

impl Config {
    pub fn config_path() -> Option<PathBuf> {
        let home = env::var_os("HOME")?;
        Some(
            PathBuf::from(home)
                .join("Library")
                .join("Application Support")
                .join("WinTab")
                .join("config.json"),
        )
    }

    pub fn load() -> Self {
        let Some(path) = Self::config_path() else {
            return Self::default();
        };
        match fs::read_to_string(&path) {
            Ok(text) => Self::from_json(&text),
            Err(_) => Self::default(),
        }
    }

    pub fn save(&self) -> Result<(), String> {
        let Some(path) = Self::config_path() else {
            return Err("HOME environment variable not set".to_string());
        };
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
        let tmp = path.with_extension("json.tmp");
        fs::write(&tmp, self.to_json()).map_err(|e| e.to_string())?;
        fs::rename(&tmp, &path).map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn to_json(&self) -> String {
        format!(
            "{{\n  \"shortcut_mode\": \"{}\",\n  \"preview_mode\": \"{}\",\n  \"space_scope\": \"{}\",\n  \"show_minimized\": {},\n  \"launch_at_login\": {},\n  \"language\": \"{}\"\n}}\n",
            self.shortcut_mode.as_str(),
            self.preview_mode.as_str(),
            self.space_scope.as_str(),
            self.show_minimized,
            self.launch_at_login,
            self.language.as_str()
        )
    }

    pub fn from_json(text: &str) -> Self {
        let mut cfg = Self::default();
        for raw_line in text.lines() {
            let line = raw_line.trim().trim_end_matches(',');
            let Some((k_raw, v_raw)) = line.split_once(':') else {
                continue;
            };
            let key = k_raw.trim().trim_matches('"');
            let val = v_raw.trim().trim_matches('"');
            match key {
                "shortcut_mode" => cfg.shortcut_mode = ShortcutMode::from_str(val),
                "preview_mode" => cfg.preview_mode = PreviewMode::from_str(val),
                "space_scope" => cfg.space_scope = SpaceScope::from_str(val),
                "show_minimized" => cfg.show_minimized = val == "true",
                "launch_at_login" => cfg.launch_at_login = val == "true",
                "language" => cfg.language = Language::from_str(val),
                _ => {}
            }
        }
        cfg
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_json_roundtrip() {
        let cfg = Config {
            shortcut_mode: ShortcutMode::OptTab,
            preview_mode: PreviewMode::NoScreenRecording,
            space_scope: SpaceScope::Current,
            show_minimized: false,
            launch_at_login: false,
            language: Language::Ru,
        };
        let encoded = cfg.to_json();
        let decoded = Config::from_json(&encoded);
        assert_eq!(cfg, decoded);
    }

    #[test]
    fn config_tolerates_partial_and_unknown_fields() {
        let raw = r#"{
            "shortcut_mode": "both",
            "unknown_future_field": 123,
            "show_minimized": false
        }"#;
        let decoded = Config::from_json(raw);
        assert_eq!(decoded.shortcut_mode, ShortcutMode::Both);
        assert_eq!(decoded.preview_mode, PreviewMode::OnDemand);
        assert_eq!(decoded.space_scope, SpaceScope::All);
        assert!(!decoded.show_minimized);
        assert!(decoded.launch_at_login);
    }
}
