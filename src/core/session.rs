use std::path::PathBuf;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct SessionTabState {
    pub path: Option<PathBuf>,
    pub title: String,
    pub draft_content: Option<String>,
    pub cursor_offset: usize,
    pub scroll_line: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NotepadSession {
    pub tabs: Vec<SessionTabState>,
    pub active_tab: usize,
    pub word_wrap: bool,
    pub zoom: f32,
}

impl Default for NotepadSession {
    fn default() -> Self {
        Self {
            tabs: Vec::new(),
            active_tab: 0,
            word_wrap: false,
            zoom: 1.0,
        }
    }
}

impl NotepadSession {
    pub fn session_path() -> Option<PathBuf> {
        std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .map(|p| p.join("RustNotepad").join("session.json"))
    }

    pub fn load() -> Self {
        let Some(path) = Self::session_path() else {
            return Self::default();
        };
        std::fs::read_to_string(path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self) -> Result<(), String> {
        let Some(path) = Self::session_path() else {
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("Failed to create session dir: {e}"))?;
        }
        let json = serde_json::to_string_pretty(self)
            .map_err(|e| format!("Failed to serialize session: {e}"))?;
        std::fs::write(path, json).map_err(|e| format!("Failed to write session: {e}"))
    }
}
