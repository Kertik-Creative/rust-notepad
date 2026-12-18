use std::cell::RefCell;
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::PathBuf;
use std::process::Command;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use crossbeam_channel::{unbounded, Receiver, Sender};
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Direct2D::Common::{D2D1_COLOR_F, D2D_RECT_F};
use windows_numerics::Vector2;
use windows::Win32::Graphics::DirectWrite::{IDWriteTextFormat, DWRITE_HIT_TEST_METRICS};
use windows::Win32::Graphics::Dwm::{
    DwmExtendFrameIntoClientArea, DwmSetWindowAttribute, DWMSBT_TABBEDWINDOW,
    DWMWA_SYSTEMBACKDROP_TYPE, DWMWA_USE_IMMERSIVE_DARK_MODE, DWMWA_WINDOW_CORNER_PREFERENCE,
    DWMWCP_ROUND, DWM_SYSTEMBACKDROP_TYPE, DWM_WINDOW_CORNER_PREFERENCE,
};
use windows::Win32::Graphics::Gdi::{
    BeginPaint, EndPaint, GetMonitorInfoW, InvalidateRect, MonitorFromWindow, ScreenToClient,
    MONITORINFO, MONITOR_DEFAULTTONEAREST, PAINTSTRUCT,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::MARGINS;
use windows::Win32::UI::HiDpi::{
    GetDpiForSystem, GetDpiForWindow, SetProcessDpiAwarenessContext,
    DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows::Win32::UI::Input::Ime::{
    ImmGetCompositionStringW, ImmGetContext, ImmReleaseContext, ImmSetCompositionWindow,
    CFS_POINT, COMPOSITIONFORM, GCS_COMPSTR, GCS_RESULTSTR,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetKeyState, ReleaseCapture, SetCapture, VK_BACK, VK_CONTROL, VK_DELETE, VK_DOWN, VK_END,
    VK_ESCAPE, VK_HOME, VK_LEFT, VK_NEXT, VK_PRIOR, VK_RETURN, VK_RIGHT, VK_SHIFT, VK_TAB, VK_UP,
};
use windows::Win32::UI::Shell::{
    SHAppBarMessage, ABE_BOTTOM, ABE_LEFT, ABE_RIGHT, ABE_TOP, ABM_GETAUTOHIDEBAREX, ABM_GETSTATE,
    ABS_AUTOHIDE, APPBARDATA,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GetClientRect, GetMessageW,
    GetWindowLongPtrW, IsZoomed, LoadCursorW, PostMessageW, PostQuitMessage, RegisterClassExW,
    SetForegroundWindow, SetWindowLongPtrW, SetWindowPos, ShowWindow, TranslateMessage,
    CS_DBLCLKS, CS_HREDRAW, CS_VREDRAW, GWLP_USERDATA, HTBOTTOM, HTBOTTOMLEFT, HTBOTTOMRIGHT,
    HTCAPTION, HTCLIENT, HTCLOSE, HTLEFT, HTMAXBUTTON, HTMINBUTTON, HTRIGHT, HTTOP, HTTOPLEFT,
    HTTOPRIGHT, IDC_ARROW, IDC_IBEAM, MINMAXINFO, MSG, NCCALCSIZE_PARAMS, SWP_FRAMECHANGED,
    SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_NOZORDER, SW_MAXIMIZE, SW_MINIMIZE, SW_RESTORE,
    SW_SHOW, WM_APP, WM_CAPTURECHANGED, WM_CHAR, WM_CLOSE, WM_CREATE, WM_DESTROY, WM_DPICHANGED,
    WM_ERASEBKGND, WM_GETMINMAXINFO, WM_IME_COMPOSITION, WM_IME_ENDCOMPOSITION,
    WM_IME_STARTCOMPOSITION, WM_KEYDOWN, WM_LBUTTONDOWN, WM_LBUTTONUP,
    WM_MOUSEHWHEEL, WM_MOUSEMOVE, WM_MOUSEWHEEL, WM_NCACTIVATE, WM_NCCALCSIZE, WM_NCCREATE,
    WM_NCDESTROY, WM_NCHITTEST, WM_NCLBUTTONDOWN, WM_NCLBUTTONUP, WM_NCPAINT, WM_PAINT,
    WM_SETTINGCHANGE, WM_SIZE,
    WNDCLASSEXW, WS_EX_APPWINDOW, WS_OVERLAPPEDWINDOW,
};
use windows_core::BOOL;

use crate::core::buffer::TextBuffer;
use crate::core::session::{NotepadSession, SessionTabState};
use crate::platform::clipboard::{copy_text_to_clipboard, paste_text_from_clipboard};
use crate::platform::dialogs::{prompt_open_file_dialog, prompt_save_file_dialog};
use crate::platform::ipc::{start_ipc_server, IpcServerHandle, NotepadIpcMessage};
use crate::platform::watcher::FileChangeWatcher;
use crate::ui::renderer::{SharedGraphics, TextLayoutCache, WindowRenderTarget};
use crate::ui::theme::{query_system_theme, ThemeTokens};

const WINDOW_CLASS_NAME: PCWSTR = w!("RustNotepadMainWindow");
const WM_APP_WAKEUP: u32 = WM_APP + 30;

const TABBAR_H: f32 = 38.0;
const FINDBAR_H: f32 = 40.0;
const BANNER_H: f32 = 34.0;
const STATUSBAR_H: f32 = 28.0;
const GUTTER_W: f32 = 54.0;
const CAPTION_BTN_W: f32 = 46.0;
const RESIZE_BORDER_DIP: f32 = 6.0;
const TAB_WIDTH: f32 = 168.0;

#[derive(Debug, Clone)]
enum WorkerEvent {
    LineIndexReady {
        tab_id: u64,
        gen: u64,
        starts: Vec<usize>,
    },
    ExternalFileChanged {
        tab_id: u64,
        #[allow(dead_code)]
        path: PathBuf,
    },
    IpcMessage(NotepadIpcMessage),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FindFocus {
    None,
    Query,
    Replace,
}

struct EditorTab {
    id: u64,
    title: String,
    path: Option<PathBuf>,
    buffer: TextBuffer,
    cursor: usize,
    anchor: usize,
    scroll_line: usize,
    scroll_x: f32,
    external_change_pending: bool,
    #[allow(dead_code)]
    watcher: Option<FileChangeWatcher>,
}

impl EditorTab {
    fn new_untitled(id: u64) -> Self {
        Self {
            id,
            title: "Untitled".to_string(),
            path: None,
            buffer: TextBuffer::new_empty(),
            cursor: 0,
            anchor: 0,
            scroll_line: 0,
            scroll_x: 0.0,
            external_change_pending: false,
            watcher: None,
        }
    }

    fn display_title(&self) -> String {
        if self.buffer.dirty {
            format!("• {}", self.title)
        } else {
            self.title.clone()
        }
    }

    fn selection_range(&self) -> Option<(usize, usize)> {
        if self.cursor == self.anchor {
            None
        } else {
            Some((self.cursor.min(self.anchor), self.cursor.max(self.anchor)))
        }
    }
}

pub struct NotepadWindow {
    hwnd: HWND,
    dpi: u32,
    width_dip: f32,
    height_dip: f32,
    maximized: bool,
    theme: ThemeTokens,
    graphics: Rc<SharedGraphics>,
    rt: Option<WindowRenderTarget>,
    mono_fmt: IDWriteTextFormat,
    layout_cache: TextLayoutCache,
    tabs: Vec<EditorTab>,
    active_tab: usize,
    next_tab_id: u64,
    word_wrap: bool,
    zoom: f32,
    show_find: bool,
    find_focus: FindFocus,
    find_query: String,
    replace_query: String,
    find_regex: bool,
    ime_comp_text: String,
    dragging_tab: Option<usize>,
    drag_start_x: f32,
    drag_start_y: f32,
    selecting_text: bool,
    status_note: String,
    alive: Arc<AtomicBool>,
    generation: Arc<AtomicU64>,
    event_tx: Sender<WorkerEvent>,
    event_rx: Receiver<WorkerEvent>,
    _ipc: Option<IpcServerHandle>,
}

impl NotepadWindow {
    fn current_tab(&self) -> &EditorTab {
        &self.tabs[self.active_tab.min(self.tabs.len().saturating_sub(1))]
    }

    fn current_tab_mut(&mut self) -> &mut EditorTab {
        let idx = self.active_tab.min(self.tabs.len().saturating_sub(1));
        &mut self.tabs[idx]
    }

    fn line_height_dip(&self) -> f32 {
        (20.0 * self.zoom).max(12.0)
    }

    fn editor_top_dip(&self) -> f32 {
        let mut top = TABBAR_H;
        if self.show_find {
            top += FINDBAR_H;
        }
        if self.current_tab().external_change_pending {
            top += BANNER_H;
        }
        top
    }

    fn editor_bottom_dip(&self) -> f32 {
        (self.height_dip - STATUSBAR_H).max(self.editor_top_dip() + 24.0)
    }

    fn visible_lines_count(&self) -> usize {
        let h = (self.editor_bottom_dip() - self.editor_top_dip()).max(16.0);
        (h / self.line_height_dip()).floor().max(1.0) as usize
    }

    fn rebuild_mono_format(&mut self) {
        let size = (13.5 * self.zoom).clamp(8.0, 48.0);
        if let Ok(fmt) = self.graphics.create_mono_format(size, self.word_wrap) {
            self.mono_fmt = fmt;
            self.layout_cache.clear();
        }
    }

    fn open_file_in_tab(&mut self, path: PathBuf) {
        // Reuse existing tab if already open
        if let Some(idx) = self.tabs.iter().position(|t| t.path.as_ref() == Some(&path)) {
            self.active_tab = idx;
            let _ = unsafe { InvalidateRect(Some(self.hwnd), None, false) };
            return;
        }

        let buf = match TextBuffer::open_mapped(&path) {
            Ok(b) => b,
            Err(e) => {
                self.status_note = format!("Open failed: {e}");
                let _ = unsafe { InvalidateRect(Some(self.hwnd), None, false) };
                return;
            }
        };

        let tab_id = self.next_tab_id;
        self.next_tab_id += 1;
        let title = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "File".to_string());

        let needs_bg_index = !buf.is_fully_indexed();
        let bg_buf_clone = if needs_bg_index {
            Some(buf.clone())
        } else {
            None
        };

        let tx_watch = self.event_tx.clone();
        let hwnd_raw = self.hwnd.0 as isize;
        let watcher = FileChangeWatcher::watch(
            path.clone(),
            Box::new(move |changed_path| {
                let _ = tx_watch.send(WorkerEvent::ExternalFileChanged {
                    tab_id,
                    path: changed_path,
                });
                unsafe {
                    let _ = PostMessageW(
                        Some(HWND(hwnd_raw as *mut _)),
                        WM_APP_WAKEUP,
                        WPARAM(0),
                        LPARAM(0),
                    );
                }
            }),
        );

        let tab = EditorTab {
            id: tab_id,
            title,
            path: Some(path),
            buffer: buf,
            cursor: 0,
            anchor: 0,
            scroll_line: 0,
            scroll_x: 0.0,
            external_change_pending: false,
            watcher,
        };

        // Replace single clean Untitled tab if empty
        if self.tabs.len() == 1
            && self.tabs[0].path.is_none()
            && !self.tabs[0].buffer.dirty
            && self.tabs[0].buffer.total_bytes() == 0
        {
            self.tabs[0] = tab;
            self.active_tab = 0;
        } else {
            self.tabs.push(tab);
            self.active_tab = self.tabs.len() - 1;
        }

        if let Some(bg_buf) = bg_buf_clone {
            let gen = self.generation.load(Ordering::Acquire);
            let current_gen = Arc::clone(&self.generation);
            let alive = Arc::clone(&self.alive);
            let tx = self.event_tx.clone();
            self.status_note = "Indexing huge file in background...".to_string();
            thread::spawn(move || {
                if let Some(starts) = bg_buf.scan_mapped_line_starts() {
                    if alive.load(Ordering::Acquire) && current_gen.load(Ordering::Acquire) == gen
                    {
                        let _ = tx.send(WorkerEvent::LineIndexReady {
                            tab_id,
                            gen,
                            starts,
                        });
                        unsafe {
                            let _ = PostMessageW(
                                Some(HWND(hwnd_raw as *mut _)),
                                WM_APP_WAKEUP,
                                WPARAM(0),
                                LPARAM(0),
                            );
                        }
                    }
                }
            });
        } else {
            self.status_note = "Opened".to_string();
        }
        self.layout_cache.clear();
        let _ = unsafe { InvalidateRect(Some(self.hwnd), None, false) };
    }

    fn save_active_tab(&mut self, force_save_as: bool) {
        let existing_path = self.current_tab().path.clone();
        let target_path = if !force_save_as {
            existing_path
        } else {
            None
        };

        let path = match target_path {
            Some(p) => p,
            None => {
                let default_name = self.current_tab().title.clone();
                match prompt_save_file_dialog(self.hwnd, &default_name) {
                    Ok(Some(p)) => p,
                    Ok(None) => return,
                    Err(e) => {
                        self.status_note = format!("Save failed: {e}");
                        return;
                    }
                }
            }
        };

        let res = self.current_tab_mut().buffer.save_to_path(&path);
        match res {
            Ok(()) => {
                let title = path
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_else(|| "File".to_string());
                let tab = self.current_tab_mut();
                tab.path = Some(path);
                tab.title = title;
                tab.external_change_pending = false;
                self.status_note = "Saved".to_string();
            }
            Err(e) => self.status_note = e,
        }
    }

    fn reload_active_tab(&mut self) {
        let Some(path) = self.current_tab().path.clone() else {
            return;
        };
        match TextBuffer::open_mapped(&path) {
            Ok(buf) => {
                let tab = self.current_tab_mut();
                tab.buffer = buf;
                tab.cursor = 0;
                tab.anchor = 0;
                tab.scroll_line = 0;
                tab.external_change_pending = false;
                self.layout_cache.clear();
                self.status_note = "Reloaded from disk".to_string();
            }
            Err(e) => self.status_note = format!("Reload failed: {e}"),
        }
    }

    fn ensure_cursor_visible(&mut self) {
        let vis = self.visible_lines_count();
        let tab = self.current_tab_mut();
        let (line, _) = tab.buffer.offset_to_line_col(tab.cursor);
        if line < tab.scroll_line {
            tab.scroll_line = line;
        } else if line >= tab.scroll_line + vis {
            tab.scroll_line = line + 1 - vis;
        }
    }

    fn insert_text_at_cursor(&mut self, text: &str) {
        let tab = self.current_tab_mut();
        if let Some((s, e)) = tab.selection_range() {
            tab.cursor = tab.buffer.delete(s, e);
            tab.anchor = tab.cursor;
        }
        let next = tab.buffer.insert(tab.cursor, text);
        tab.cursor = next;
        tab.anchor = next;
        self.layout_cache.clear();
        self.ensure_cursor_visible();
    }

    fn backspace(&mut self) {
        let tab = self.current_tab_mut();
        if let Some((s, e)) = tab.selection_range() {
            tab.cursor = tab.buffer.delete(s, e);
            tab.anchor = tab.cursor;
        } else if tab.cursor > 0 {
            let (line, col) = tab.buffer.offset_to_line_col(tab.cursor);
            let del_start = if col > 0 {
                let line_str = tab.buffer.line_str(line);
                let prefix = &line_str[..col.min(line_str.len())];
                let prev_ch_len = prefix.chars().last().map(|c| c.len_utf8()).unwrap_or(1);
                tab.cursor.saturating_sub(prev_ch_len)
            } else {
                // Delete \r\n or \n
                let slice = tab.buffer.slice_bytes(tab.cursor.saturating_sub(2), tab.cursor);
                if slice == b"\r\n" {
                    tab.cursor - 2
                } else {
                    tab.cursor - 1
                }
            };
            tab.cursor = tab.buffer.delete(del_start, tab.cursor);
            tab.anchor = tab.cursor;
        }
        self.layout_cache.clear();
        self.ensure_cursor_visible();
    }

    fn delete_forward(&mut self) {
        let tab = self.current_tab_mut();
        if let Some((s, e)) = tab.selection_range() {
            tab.cursor = tab.buffer.delete(s, e);
            tab.anchor = tab.cursor;
        } else if tab.cursor < tab.buffer.total_bytes() {
            let slice = tab
                .buffer
                .slice_bytes(tab.cursor, (tab.cursor + 4).min(tab.buffer.total_bytes()));
            let del_len = if slice.starts_with(b"\r\n") {
                2
            } else {
                let s = String::from_utf8_lossy(&slice);
                s.chars().next().map(|c| c.len_utf8()).unwrap_or(1)
            };
            tab.cursor = tab.buffer.delete(tab.cursor, tab.cursor + del_len);
            tab.anchor = tab.cursor;
        }
        self.layout_cache.clear();
        self.ensure_cursor_visible();
    }

    fn move_cursor_line_col(&mut self, d_line: isize, d_col: isize, extend_sel: bool) {
        let tab = self.current_tab_mut();
        let (line, col) = tab.buffer.offset_to_line_col(tab.cursor);
        let max_line = tab.buffer.line_count().saturating_sub(1);
        let new_line = (line as isize + d_line).clamp(0, max_line as isize) as usize;
        let target_col = if d_line != 0 {
            col
        } else if d_col < 0 {
            let line_str = tab.buffer.line_str(new_line);
            let prefix = &line_str[..col.min(line_str.len())];
            if let Some(ch) = prefix.chars().last() {
                col.saturating_sub(ch.len_utf8())
            } else if new_line > 0 {
                let prev_len = tab.buffer.line_str(new_line - 1).len();
                let off = tab.buffer.line_col_to_offset(new_line - 1, prev_len);
                tab.cursor = off;
                if !extend_sel {
                    tab.anchor = off;
                }
                self.ensure_cursor_visible();
                return;
            } else {
                0
            }
        } else if d_col > 0 {
            let line_str = tab.buffer.line_str(new_line);
            if col < line_str.len() {
                let rest = &line_str[col..];
                let step = rest.chars().next().map(|c| c.len_utf8()).unwrap_or(1);
                col + step
            } else if new_line < max_line {
                let off = tab.buffer.line_col_to_offset(new_line + 1, 0);
                tab.cursor = off;
                if !extend_sel {
                    tab.anchor = off;
                }
                self.ensure_cursor_visible();
                return;
            } else {
                col
            }
        } else {
            col
        };
        let new_off = tab.buffer.line_col_to_offset(new_line, target_col);
        tab.cursor = new_off;
        if !extend_sel {
            tab.anchor = new_off;
        }
        self.ensure_cursor_visible();
    }

    fn tear_off_tab(&mut self, idx: usize) {
        if self.tabs.len() <= 1 || idx >= self.tabs.len() {
            return;
        }
        let tab = self.tabs.remove(idx);
        if self.active_tab >= self.tabs.len() {
            self.active_tab = self.tabs.len().saturating_sub(1);
        }
        if let Ok(exe) = std::env::current_exe() {
            if let Some(path) = tab.path {
                let _ = Command::new(exe).arg("--new-window").arg(path).spawn();
            } else {
                let tmp = std::env::temp_dir().join(format!("rust-notepad-tearoff-{}.txt", tab.id));
                let _ = std::fs::write(&tmp, tab.buffer.to_full_string());
                let _ = Command::new(exe).arg("--new-window").arg(tmp).spawn();
            }
        }
    }

    fn save_session(&self) {
        let session = NotepadSession {
            tabs: self
                .tabs
                .iter()
                .map(|t| SessionTabState {
                    path: t.path.clone(),
                    title: t.title.clone(),
                    draft_content: if t.path.is_none() && t.buffer.total_bytes() <= 1024 * 1024 {
                        Some(t.buffer.to_full_string())
                    } else {
                        None
                    },
                    cursor_offset: t.cursor,
                    scroll_line: t.scroll_line,
                })
                .collect(),
            active_tab: self.active_tab,
            word_wrap: self.word_wrap,
            zoom: self.zoom,
        };
        let _ = session.save();
    }

    fn process_worker_events(&mut self) {
        while let Ok(ev) = self.event_rx.try_recv() {
            match ev {
                WorkerEvent::LineIndexReady { tab_id, gen, starts } => {
                    if gen == self.generation.load(Ordering::Acquire) {
                        if let Some(tab) = self.tabs.iter_mut().find(|t| t.id == tab_id) {
                            let lines = starts.len();
                            tab.buffer.apply_background_line_starts(starts);
                            self.status_note = format!("Indexed {lines} lines");
                        }
                    }
                }
                WorkerEvent::ExternalFileChanged { tab_id, .. } => {
                    if let Some(tab) = self.tabs.iter_mut().find(|t| t.id == tab_id) {
                        tab.external_change_pending = true;
                    }
                }
                WorkerEvent::IpcMessage(msg) => {
                    unsafe {
                        let _ = ShowWindow(self.hwnd, SW_SHOW);
                        let _ = SetForegroundWindow(self.hwnd);
                    }
                    match msg {
                        NotepadIpcMessage::Activate => {}
                        NotepadIpcMessage::OpenFile(p) => self.open_file_in_tab(p),
                        NotepadIpcMessage::MergeTab {
                            title,
                            path,
                            content,
                        } => {
                            let id = self.next_tab_id;
                            self.next_tab_id += 1;
                            self.tabs.push(EditorTab {
                                id,
                                title,
                                path,
                                buffer: TextBuffer::from_string(content),
                                cursor: 0,
                                anchor: 0,
                                scroll_line: 0,
                                scroll_x: 0.0,
                                external_change_pending: false,
                                watcher: None,
                            });
                            self.active_tab = self.tabs.len() - 1;
                        }
                    }
                }
            }
        }
        let _ = unsafe { InvalidateRect(Some(self.hwnd), None, false) };
    }

    fn update_ime_position(&self) {
        let tab = self.current_tab();
        let (line, col) = tab.buffer.offset_to_line_col(tab.cursor);
        let lh = self.line_height_dip();
        let rel_line = line.saturating_sub(tab.scroll_line) as f32;
        let x_dip = GUTTER_W + 10.0 - tab.scroll_x + (col as f32 * 7.5 * self.zoom);
        let y_dip = self.editor_top_dip() + 4.0 + rel_line * lh;
        let scale = self.dpi as f32 / 96.0;
        let himc = unsafe { ImmGetContext(self.hwnd) };
        if !himc.is_invalid() && !himc.0.is_null() {
            let cf = COMPOSITIONFORM {
                dwStyle: CFS_POINT,
                ptCurrentPos: POINT {
                    x: (x_dip * scale).round() as i32,
                    y: (y_dip * scale).round() as i32,
                },
                rcArea: RECT::default(),
            };
            unsafe {
                let _ = ImmSetCompositionWindow(himc, &cf);
                let _ = ImmReleaseContext(self.hwnd, himc);
            }
        }
    }

    fn hit_test_cursor_from_point(&mut self, x_dip: f32, y_dip: f32) -> usize {
        let top = self.editor_top_dip() + 4.0;
        let lh = self.line_height_dip();
        let rel_y = (y_dip - top).max(0.0);
        let line_offset = (rel_y / lh).floor() as usize;

        let tab_scroll = self.current_tab().scroll_line;
        let max_line = self.current_tab().buffer.line_count().saturating_sub(1);
        let line_idx = (tab_scroll + line_offset).min(max_line);
        let line_str = self.current_tab().buffer.line_str(line_idx);
        let scroll_x = self.current_tab().scroll_x;
        let text_x = (x_dip - (GUTTER_W + 10.0 - scroll_x)).max(0.0);

        let mut col_bytes = 0usize;
        let mut h = DefaultHasher::new();
        line_str.hash(&mut h);
        let text_hash = h.finish();
        let zoom_key = (self.zoom * 100.0).round() as u32;
        let max_w = if self.word_wrap {
            (self.width_dip - GUTTER_W - 24.0).max(64.0)
        } else {
            100_000.0
        };

        if let Ok(layout) = self.layout_cache.get_or_create(
            &self.graphics.dwrite_factory,
            &self.mono_fmt,
            line_idx,
            &line_str,
            max_w,
            zoom_key,
            self.word_wrap,
            text_hash,
        ) {
            let mut is_trailing = BOOL(0);
            let mut is_inside = BOOL(0);
            let mut metrics = DWRITE_HIT_TEST_METRICS::default();
            if unsafe {
                layout.HitTestPoint(text_x, 2.0, &mut is_trailing, &mut is_inside, &mut metrics)
            }
            .is_ok()
            {
                let utf16_pos = metrics.textPosition as usize + usize::from(is_trailing.as_bool());
                let mut u16_count = 0usize;
                for (byte_i, ch) in line_str.char_indices() {
                    if u16_count >= utf16_pos {
                        col_bytes = byte_i;
                        break;
                    }
                    u16_count += ch.len_utf16();
                    col_bytes = byte_i + ch.len_utf8();
                }
            }
        }
        self.current_tab().buffer.line_col_to_offset(line_idx, col_bytes)
    }

    fn paint(&mut self) {
        let mut ps = PAINTSTRUCT::default();
        let _hdc = unsafe { BeginPaint(self.hwnd, &mut ps) };

        let mut rc = RECT::default();
        unsafe {
            let _ = GetClientRect(self.hwnd, &mut rc);
        }
        let px_w = (rc.right - rc.left).max(1) as u32;
        let px_h = (rc.bottom - rc.top).max(1) as u32;

        if self.rt.is_none() {
            if let Ok(rt) = WindowRenderTarget::new(&self.graphics, self.hwnd, px_w, px_h, self.dpi)
            {
                self.rt = Some(rt);
            }
        }

        let Some(rt) = self.rt.take() else {
            unsafe {
                let _ = EndPaint(self.hwnd, &ps);
            }
            return;
        };

        unsafe {
            rt.rt.BeginDraw();
            rt.rt.Clear(Some(&self.theme.surface_base));
        }

        // Tab Bar
        for (i, tab) in self.tabs.iter().enumerate() {
            let x0 = 8.0 + i as f32 * (TAB_WIDTH + 4.0);
            let rect = D2D_RECT_F {
                left: x0,
                top: 6.0,
                right: x0 + TAB_WIDTH,
                bottom: TABBAR_H,
            };
            if i == self.active_tab {
                rt.fill_rounded_rect(rect, 6.0, self.theme.tab_active);
            } else {
                rt.fill_rounded_rect(rect, 6.0, self.theme.tab_hover);
            }
            rt.draw_text(
                &tab.display_title(),
                D2D_RECT_F {
                    left: x0 + 10.0,
                    top: 6.0,
                    right: x0 + TAB_WIDTH - 24.0,
                    bottom: TABBAR_H,
                },
                if i == self.active_tab {
                    &self.graphics.text_ui_bold
                } else {
                    &self.graphics.text_ui
                },
                self.theme.text_primary,
            );
            rt.draw_text(
                "×",
                D2D_RECT_F {
                    left: x0 + TAB_WIDTH - 22.0,
                    top: 6.0,
                    right: x0 + TAB_WIDTH - 4.0,
                    bottom: TABBAR_H,
                },
                &self.graphics.text_center,
                self.theme.text_secondary,
            );
        }

        // "+" New tab button
        let plus_x = 8.0 + self.tabs.len() as f32 * (TAB_WIDTH + 4.0) + 2.0;
        if plus_x + 28.0 < self.width_dip - CAPTION_BTN_W * 3.0 {
            rt.draw_text(
                "+",
                D2D_RECT_F {
                    left: plus_x,
                    top: 6.0,
                    right: plus_x + 28.0,
                    bottom: TABBAR_H,
                },
                &self.graphics.text_center,
                self.theme.text_primary,
            );
        }

        // Caption buttons
        let close_l = self.width_dip - CAPTION_BTN_W;
        let max_l = close_l - CAPTION_BTN_W;
        let min_l = max_l - CAPTION_BTN_W;
        for (l, glyph) in [
            (min_l, "—"),
            (max_l, if self.maximized { "❐" } else { "□" }),
            (close_l, "✕"),
        ] {
            rt.draw_text(
                glyph,
                D2D_RECT_F {
                    left: l,
                    top: 0.0,
                    right: l + CAPTION_BTN_W,
                    bottom: TABBAR_H,
                },
                &self.graphics.text_center,
                self.theme.text_primary,
            );
        }

        // Optional Find/Replace Bar
        let mut y_cursor = TABBAR_H;
        if self.show_find {
            let fb = D2D_RECT_F {
                left: 0.0,
                top: y_cursor,
                right: self.width_dip,
                bottom: y_cursor + FINDBAR_H,
            };
            rt.fill_rect(fb, self.theme.banner_bg);
            let q_rect = D2D_RECT_F {
                left: 12.0,
                top: y_cursor + 6.0,
                right: 230.0,
                bottom: y_cursor + FINDBAR_H - 6.0,
            };
            rt.fill_rounded_rect(q_rect, 4.0, self.theme.editor_bg);
            rt.draw_rounded_rect(
                q_rect,
                4.0,
                if self.find_focus == FindFocus::Query {
                    self.theme.accent
                } else {
                    self.theme.border_hairline
                },
                1.0,
            );
            let q_disp = if self.find_query.is_empty() {
                "Find..."
            } else {
                &self.find_query
            };
            rt.draw_text(
                q_disp,
                D2D_RECT_F {
                    left: q_rect.left + 8.0,
                    ..q_rect
                },
                &self.graphics.text_ui,
                if self.find_query.is_empty() {
                    self.theme.text_secondary
                } else {
                    self.theme.text_primary
                },
            );

            let r_rect = D2D_RECT_F {
                left: 240.0,
                top: y_cursor + 6.0,
                right: 430.0,
                bottom: y_cursor + FINDBAR_H - 6.0,
            };
            rt.fill_rounded_rect(r_rect, 4.0, self.theme.editor_bg);
            rt.draw_rounded_rect(
                r_rect,
                4.0,
                if self.find_focus == FindFocus::Replace {
                    self.theme.accent
                } else {
                    self.theme.border_hairline
                },
                1.0,
            );
            let r_disp = if self.replace_query.is_empty() {
                "Replace..."
            } else {
                &self.replace_query
            };
            rt.draw_text(
                r_disp,
                D2D_RECT_F {
                    left: r_rect.left + 8.0,
                    ..r_rect
                },
                &self.graphics.text_ui,
                if self.replace_query.is_empty() {
                    self.theme.text_secondary
                } else {
                    self.theme.text_primary
                },
            );

            let rx_rect = D2D_RECT_F {
                left: 440.0,
                top: y_cursor + 6.0,
                right: 482.0,
                bottom: y_cursor + FINDBAR_H - 6.0,
            };
            if self.find_regex {
                rt.fill_rounded_rect(rx_rect, 4.0, self.theme.selection_bg);
            }
            rt.draw_rounded_rect(rx_rect, 4.0, self.theme.border_hairline, 1.0);
            rt.draw_text(".*", rx_rect, &self.graphics.text_center, self.theme.text_primary);

            let next_rect = D2D_RECT_F {
                left: 490.0,
                top: y_cursor + 6.0,
                right: 550.0,
                bottom: y_cursor + FINDBAR_H - 6.0,
            };
            rt.fill_rounded_rect(next_rect, 4.0, self.theme.accent);
            rt.draw_text(
                "Next",
                next_rect,
                &self.graphics.text_center,
                D2D1_COLOR_F {
                    r: 1.0,
                    g: 1.0,
                    b: 1.0,
                    a: 1.0,
                },
            );

            let rep_rect = D2D_RECT_F {
                left: 558.0,
                top: y_cursor + 6.0,
                right: 642.0,
                bottom: y_cursor + FINDBAR_H - 6.0,
            };
            rt.draw_rounded_rect(rep_rect, 4.0, self.theme.border_hairline, 1.0);
            rt.draw_text(
                "Replace All",
                rep_rect,
                &self.graphics.text_center,
                self.theme.text_primary,
            );
            y_cursor += FINDBAR_H;
        }

        // Optional External Change Banner
        if self.current_tab().external_change_pending {
            let br = D2D_RECT_F {
                left: 0.0,
                top: y_cursor,
                right: self.width_dip,
                bottom: y_cursor + BANNER_H,
            };
            rt.fill_rect(br, self.theme.banner_bg);
            rt.draw_text(
                "This file was modified externally.",
                D2D_RECT_F {
                    left: 14.0,
                    top: y_cursor,
                    right: 320.0,
                    bottom: y_cursor + BANNER_H,
                },
                &self.graphics.text_ui,
                self.theme.text_primary,
            );
            let reload_r = D2D_RECT_F {
                left: 330.0,
                top: y_cursor + 5.0,
                right: 400.0,
                bottom: y_cursor + BANNER_H - 5.0,
            };
            rt.fill_rounded_rect(reload_r, 4.0, self.theme.accent);
            rt.draw_text(
                "Reload",
                reload_r,
                &self.graphics.text_center,
                D2D1_COLOR_F {
                    r: 1.0,
                    g: 1.0,
                    b: 1.0,
                    a: 1.0,
                },
            );
            let ign_r = D2D_RECT_F {
                left: 408.0,
                top: y_cursor + 5.0,
                right: 478.0,
                bottom: y_cursor + BANNER_H - 5.0,
            };
            rt.draw_rounded_rect(ign_r, 4.0, self.theme.border_hairline, 1.0);
            rt.draw_text("Ignore", ign_r, &self.graphics.text_center, self.theme.text_primary);
        }

        // Editor & Gutter
        let ed_top = self.editor_top_dip();
        let ed_bot = self.editor_bottom_dip();
        rt.fill_rect(
            D2D_RECT_F {
                left: 0.0,
                top: ed_top,
                right: GUTTER_W,
                bottom: ed_bot,
            },
            self.theme.gutter_bg,
        );
        rt.fill_rect(
            D2D_RECT_F {
                left: GUTTER_W,
                top: ed_top,
                right: self.width_dip,
                bottom: ed_bot,
            },
            self.theme.editor_bg,
        );
        rt.draw_line(
            Vector2 { X: GUTTER_W, Y: ed_top },
            Vector2 { X: GUTTER_W, Y: ed_bot },
            self.theme.border_hairline,
            1.0,
        );

        let lh = self.line_height_dip();
        let vis = self.visible_lines_count() + 1;
        let zoom_key = (self.zoom * 100.0).round() as u32;
        let max_w = if self.word_wrap {
            (self.width_dip - GUTTER_W - 24.0).max(64.0)
        } else {
            100_000.0
        };

        let (scroll_line, scroll_x, cursor_off, sel_range, total_lines) = {
            let tab = self.current_tab();
            (
                tab.scroll_line,
                tab.scroll_x,
                tab.cursor,
                tab.selection_range(),
                tab.buffer.line_count(),
            )
        };
        let (cur_line, cur_col) = self.current_tab().buffer.offset_to_line_col(cursor_off);

        unsafe {
            rt.rt.PushAxisAlignedClip(
                &D2D_RECT_F {
                    left: 0.0,
                    top: ed_top,
                    right: self.width_dip,
                    bottom: ed_bot,
                },
                windows::Win32::Graphics::Direct2D::D2D1_ANTIALIAS_MODE_PER_PRIMITIVE,
            );
        }

        for row in 0..vis {
            let li = scroll_line + row;
            if li >= total_lines {
                break;
            }
            let y = ed_top + 4.0 + row as f32 * lh;
            let num_str = format!("{}", li + 1);
            rt.draw_text(
                &num_str,
                D2D_RECT_F {
                    left: 4.0,
                    top: y,
                    right: GUTTER_W - 8.0,
                    bottom: y + lh,
                },
                &self.graphics.text_ui,
                self.theme.text_secondary,
            );

            let line_str = self.current_tab().buffer.line_str(li);
            let mut hasher = DefaultHasher::new();
            line_str.hash(&mut hasher);
            let text_hash = hasher.finish();

            if let Ok(layout) = self.layout_cache.get_or_create(
                &self.graphics.dwrite_factory,
                &self.mono_fmt,
                li,
                &line_str,
                max_w,
                zoom_key,
                self.word_wrap,
                text_hash,
            ) {
                let line_start_off = self.current_tab().buffer.line_col_to_offset(li, 0);
                let line_end_off = line_start_off + line_str.len();

                // Selection highlight on this line
                if let Some((ss, se)) = sel_range {
                    if se > line_start_off && ss <= line_end_off {
                        let ls = ss.saturating_sub(line_start_off).min(line_str.len());
                        let le = se.saturating_sub(line_start_off).min(line_str.len());
                        let u16_s = line_str[..ls].encode_utf16().count() as u32;
                        let u16_len = line_str[ls..le].encode_utf16().count().max(1) as u32;
                        let mut count = 0u32;
                        let _ = unsafe { layout.HitTestTextRange(u16_s, u16_len, 0.0, 0.0, None, &mut count) };
                        if count > 0 {
                            let mut metrics = vec![DWRITE_HIT_TEST_METRICS::default(); count as usize];
                            if unsafe {
                                layout.HitTestTextRange(
                                    u16_s,
                                    u16_len,
                                    GUTTER_W + 10.0 - scroll_x,
                                    y,
                                    Some(&mut metrics),
                                    &mut count,
                                )
                            }
                            .is_ok()
                            {
                                for m in &metrics[..count as usize] {
                                    rt.fill_rect(
                                        D2D_RECT_F {
                                            left: m.left,
                                            top: m.top,
                                            right: m.left + m.width.max(4.0),
                                            bottom: m.top + lh,
                                        },
                                        self.theme.selection_bg,
                                    );
                                }
                            }
                        }
                    }
                }

                rt.draw_layout(
                    Vector2 {
                        X: GUTTER_W + 10.0 - scroll_x,
                        Y: y,
                    },
                    &layout,
                    self.theme.text_primary,
                );

                // Caret
                if li == cur_line {
                    let u16_pos = line_str[..cur_col.min(line_str.len())]
                        .encode_utf16()
                        .count() as u32;
                    let mut cx = 0.0f32;
                    let mut cy = 0.0f32;
                    let mut hm = DWRITE_HIT_TEST_METRICS::default();
                    let _ = unsafe {
                        layout.HitTestTextPosition(u16_pos, false, &mut cx, &mut cy, &mut hm)
                    };
                    let caret_x = GUTTER_W + 10.0 - scroll_x + cx;
                    rt.draw_line(
                        Vector2 {
                            X: caret_x,
                            Y: y + 1.0,
                        },
                        Vector2 {
                            X: caret_x,
                            Y: y + lh - 2.0,
                        },
                        self.theme.caret,
                        1.5,
                    );
                }
            }
        }

        unsafe {
            rt.rt.PopAxisAlignedClip();
        }

        // Status Bar
        let sb_rect = D2D_RECT_F {
            left: 0.0,
            top: ed_bot,
            right: self.width_dip,
            bottom: self.height_dip,
        };
        rt.fill_rect(sb_rect, self.theme.status_bg);
        rt.draw_line(
            Vector2 { X: 0.0, Y: ed_bot },
            Vector2 {
                X: self.width_dip,
                Y: ed_bot,
            },
            self.theme.border_hairline,
            1.0,
        );
        let tab = self.current_tab();
        let zoom_pct = (self.zoom * 100.0).round() as i32;
        let left_status = format!(
            "Ln {}, Col {}   |   {} lines   |   {}",
            cur_line + 1,
            cur_col + 1,
            total_lines,
            self.status_note
        );
        rt.draw_text(
            &left_status,
            D2D_RECT_F {
                left: 12.0,
                top: ed_bot,
                right: self.width_dip - 320.0,
                bottom: self.height_dip,
            },
            &self.graphics.text_ui,
            self.theme.text_secondary,
        );

        let wrap_lbl = if self.word_wrap { "Wrap: On" } else { "Wrap: Off" };
        let right_status = format!(
            "{zoom_pct}%   |   {wrap_lbl}   |   {}   |   {}",
            tab.buffer.line_ending.label(),
            tab.buffer.encoding.label()
        );
        rt.draw_text(
            &right_status,
            D2D_RECT_F {
                left: (self.width_dip - 310.0).max(12.0),
                top: ed_bot,
                right: self.width_dip - 12.0,
                bottom: self.height_dip,
            },
            &self.graphics.text_ui,
            self.theme.text_secondary,
        );

        let _ = unsafe { rt.rt.EndDraw(None, None) };
        self.rt = Some(rt);
        unsafe {
            let _ = EndPaint(self.hwnd, &ps);
        }
    }
}

fn apply_dwm_frame(hwnd: HWND, is_dark: bool) {
    let dark_val = BOOL::from(is_dark);
    let _ = unsafe {
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE,
            (&raw const dark_val).cast(),
            std::mem::size_of::<BOOL>() as u32,
        )
    };
    let backdrop: DWM_SYSTEMBACKDROP_TYPE = DWMSBT_TABBEDWINDOW;
    let _ = unsafe {
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_SYSTEMBACKDROP_TYPE,
            (&raw const backdrop).cast(),
            std::mem::size_of::<DWM_SYSTEMBACKDROP_TYPE>() as u32,
        )
    };
    let corner: DWM_WINDOW_CORNER_PREFERENCE = DWMWCP_ROUND;
    let _ = unsafe {
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_WINDOW_CORNER_PREFERENCE,
            (&raw const corner).cast(),
            std::mem::size_of::<DWM_WINDOW_CORNER_PREFERENCE>() as u32,
        )
    };
    let margins = MARGINS {
        cxLeftWidth: -1,
        cxRightWidth: -1,
        cyTopHeight: -1,
        cyBottomHeight: -1,
    };
    let _ = unsafe { DwmExtendFrameIntoClientArea(hwnd, &margins) };
}

fn adjust_maximized_client_rect(hwnd: HWND, rect: &mut RECT) {
    if !unsafe { IsZoomed(hwnd) }.as_bool() {
        return;
    }
    let hmon = unsafe { MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) };
    let mut mi = MONITORINFO {
        cbSize: std::mem::size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    if unsafe { GetMonitorInfoW(hmon, &mut mi) }.as_bool() {
        *rect = mi.rcWork;
        let mut abd = APPBARDATA {
            cbSize: std::mem::size_of::<APPBARDATA>() as u32,
            ..Default::default()
        };
        let state = unsafe { SHAppBarMessage(ABM_GETSTATE, &mut abd) };
        if (state & ABS_AUTOHIDE as usize) != 0 {
            for (edge, adj) in [
                (ABE_BOTTOM, (0, 0, 0, -2)),
                (ABE_TOP, (0, 2, 0, 0)),
                (ABE_LEFT, (2, 0, 0, 0)),
                (ABE_RIGHT, (0, 0, -2, 0)),
            ] {
                let mut q = APPBARDATA {
                    cbSize: std::mem::size_of::<APPBARDATA>() as u32,
                    uEdge: edge,
                    rc: mi.rcMonitor,
                    ..Default::default()
                };
                if unsafe { SHAppBarMessage(ABM_GETAUTOHIDEBAREX, &mut q) } != 0 {
                    rect.left += adj.0;
                    rect.top += adj.1;
                    rect.right += adj.2;
                    rect.bottom += adj.3;
                }
            }
        }
    }
}

pub fn run_notepad_app(
    initial_files: Vec<PathBuf>,
    enable_ipc: bool,
    smoke_exit_after_ms: Option<u64>,
) -> Result<(), String> {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }

    let hinst = unsafe { GetModuleHandleW(None) }
        .map_err(|e| format!("GetModuleHandleW failed: {e}"))?;
    let cursor = unsafe { LoadCursorW(None, IDC_ARROW) }.unwrap_or_default();

    let wc = WNDCLASSEXW {
        cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
        style: CS_HREDRAW | CS_VREDRAW | CS_DBLCLKS,
        lpfnWndProc: Some(main_wnd_proc),
        hInstance: hinst.into(),
        hCursor: cursor,
        lpszClassName: WINDOW_CLASS_NAME,
        ..Default::default()
    };
    unsafe {
        let _ = RegisterClassExW(&wc);
    }

    let graphics = Rc::new(SharedGraphics::new()?);
    let mono_fmt = graphics.create_mono_format(13.5, false)?;
    let (is_dark, accent) = query_system_theme();
    let theme = ThemeTokens::from_system(is_dark, accent);
    let (event_tx, event_rx) = unbounded::<WorkerEvent>();

    let sys_dpi = unsafe { GetDpiForSystem() }.max(96);
    let scale = sys_dpi as f32 / 96.0;
    let init_w = (1060.0 * scale).round() as i32;
    let init_h = (720.0 * scale).round() as i32;

    let session = if smoke_exit_after_ms.is_none() && initial_files.is_empty() {
        NotepadSession::load()
    } else {
        NotepadSession::default()
    };

    let state = Rc::new(RefCell::new(NotepadWindow {
        hwnd: HWND::default(),
        dpi: sys_dpi,
        width_dip: 1060.0,
        height_dip: 720.0,
        maximized: false,
        theme,
        graphics,
        rt: None,
        mono_fmt,
        layout_cache: TextLayoutCache::new(512),
        tabs: vec![EditorTab::new_untitled(1)],
        active_tab: 0,
        next_tab_id: 2,
        word_wrap: session.word_wrap,
        zoom: session.zoom.clamp(0.5, 3.0),
        show_find: false,
        find_focus: FindFocus::None,
        find_query: String::new(),
        replace_query: String::new(),
        find_regex: false,
        ime_comp_text: String::new(),
        dragging_tab: None,
        drag_start_x: 0.0,
        drag_start_y: 0.0,
        selecting_text: false,
        status_note: "Ready".to_string(),
        alive: Arc::new(AtomicBool::new(true)),
        generation: Arc::new(AtomicU64::new(0)),
        event_tx: event_tx.clone(),
        event_rx,
        _ipc: None,
    }));

    let raw_ptr = Rc::into_raw(Rc::clone(&state));
    let hwnd = unsafe {
        CreateWindowExW(
            WS_EX_APPWINDOW,
            WINDOW_CLASS_NAME,
            w!("Rust Notepad"),
            WS_OVERLAPPEDWINDOW,
            100,
            70,
            init_w,
            init_h,
            None,
            None,
            Some(hinst.into()),
            Some(raw_ptr.cast()),
        )
    }
    .map_err(|e| {
        unsafe {
            drop(Rc::from_raw(raw_ptr));
        }
        format!("CreateWindowExW failed: {e}")
    })?;

    {
        let mut s = state.borrow_mut();
        s.hwnd = hwnd;
        s.dpi = unsafe { GetDpiForWindow(hwnd) }.max(96);
        s.rebuild_mono_format();

        for path in initial_files {
            if path.exists() {
                s.open_file_in_tab(path);
            }
        }
        for st in session.tabs {
            if let Some(p) = st.path {
                if p.exists() {
                    s.open_file_in_tab(p);
                }
            } else if let Some(draft) = st.draft_content {
                if !draft.is_empty() {
                    let id = s.next_tab_id;
                    s.next_tab_id += 1;
                    s.tabs.push(EditorTab {
                        id,
                        title: st.title,
                        path: None,
                        buffer: TextBuffer::from_string(draft),
                        cursor: st.cursor_offset,
                        anchor: st.cursor_offset,
                        scroll_line: st.scroll_line,
                        scroll_x: 0.0,
                        external_change_pending: false,
                        watcher: None,
                    });
                }
            }
        }

        if enable_ipc && smoke_exit_after_ms.is_none() {
            let ipc_tx = event_tx.clone();
            let hwnd_raw = hwnd.0 as isize;
            s._ipc = Some(start_ipc_server(Box::new(move |msg| {
                let _ = ipc_tx.send(WorkerEvent::IpcMessage(msg));
                unsafe {
                    let _ = PostMessageW(
                        Some(HWND(hwnd_raw as *mut _)),
                        WM_APP_WAKEUP,
                        WPARAM(0),
                        LPARAM(0),
                    );
                }
            })));
        }
    }

    apply_dwm_frame(hwnd, is_dark);
    unsafe {
        let _ = SetWindowPos(
            hwnd,
            None,
            0,
            0,
            0,
            0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED | SWP_NOACTIVATE,
        );
        let _ = ShowWindow(hwnd, SW_SHOW);
    }

    if let Some(ms) = smoke_exit_after_ms {
        let hwnd_raw = hwnd.0 as isize;
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(ms));
            unsafe {
                let _ = PostMessageW(Some(HWND(hwnd_raw as *mut _)), WM_CLOSE, WPARAM(0), LPARAM(0));
            }
        });
    }

    let mut msg = MSG::default();
    while unsafe { GetMessageW(&mut msg, None, 0, 0) }.as_bool() {
        unsafe {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    Ok(())
}

fn signed_x(lp: LPARAM) -> i32 {
    (lp.0 as i16) as i32
}

fn signed_y(lp: LPARAM) -> i32 {
    ((lp.0 >> 16) as i16) as i32
}

fn is_ctrl_down() -> bool {
    unsafe { GetKeyState(VK_CONTROL.0 as i32) < 0 }
}

fn is_shift_down() -> bool {
    unsafe { GetKeyState(VK_SHIFT.0 as i32) < 0 }
}

unsafe extern "system" fn main_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    if msg == WM_NCCREATE {
        let cs = &*(lparam.0 as *const windows::Win32::UI::WindowsAndMessaging::CREATESTRUCTW);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, cs.lpCreateParams as isize);
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }

    let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const RefCell<NotepadWindow>;
    if ptr.is_null() {
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }

    if msg == WM_NCDESTROY {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        drop(Rc::from_raw(ptr));
        return LRESULT(0);
    }

    let state_rc = std::mem::ManuallyDrop::new(Rc::from_raw(ptr));
    let result = match msg {
        WM_CREATE => LRESULT(0),
        WM_ERASEBKGND => LRESULT(1),
        WM_NCPAINT => LRESULT(0),
        WM_NCACTIVATE => LRESULT(1),
        0x00AE | 0x00AF => LRESULT(0),
        WM_NCCALCSIZE => {
            if wparam.0 != 0 {
                let params = &mut *(lparam.0 as *mut NCCALCSIZE_PARAMS);
                adjust_maximized_client_rect(hwnd, &mut params.rgrc[0]);
                return LRESULT(0);
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_GETMINMAXINFO => {
            let mmi = &mut *(lparam.0 as *mut MINMAXINFO);
            let dpi = GetDpiForWindow(hwnd).max(96) as f32;
            mmi.ptMinTrackSize.x = (520.0 * dpi / 96.0).round() as i32;
            mmi.ptMinTrackSize.y = (360.0 * dpi / 96.0).round() as i32;
            LRESULT(0)
        }
        WM_NCHITTEST => {
            let mut pt = POINT {
                x: signed_x(lparam),
                y: signed_y(lparam),
            };
            let _ = ScreenToClient(hwnd, &mut pt);
            let mut rc = RECT::default();
            let _ = GetClientRect(hwnd, &mut rc);
            let dpi = GetDpiForWindow(hwnd).max(96) as f32;
            let scale = dpi / 96.0;
            let x_dip = pt.x as f32 / scale;
            let y_dip = pt.y as f32 / scale;
            let w_dip = (rc.right - rc.left) as f32 / scale;
            let h_dip = (rc.bottom - rc.top) as f32 / scale;
            let maximized = IsZoomed(hwnd).as_bool();

            if !maximized {
                let left = x_dip < RESIZE_BORDER_DIP;
                let right = x_dip >= w_dip - RESIZE_BORDER_DIP;
                let top = y_dip < RESIZE_BORDER_DIP;
                let bottom = y_dip >= h_dip - RESIZE_BORDER_DIP;
                if top && left {
                    return LRESULT(HTTOPLEFT as isize);
                }
                if top && right {
                    return LRESULT(HTTOPRIGHT as isize);
                }
                if bottom && left {
                    return LRESULT(HTBOTTOMLEFT as isize);
                }
                if bottom && right {
                    return LRESULT(HTBOTTOMRIGHT as isize);
                }
                if left {
                    return LRESULT(HTLEFT as isize);
                }
                if right {
                    return LRESULT(HTRIGHT as isize);
                }
                if top {
                    return LRESULT(HTTOP as isize);
                }
                if bottom {
                    return LRESULT(HTBOTTOM as isize);
                }
            }

            if y_dip < TABBAR_H {
                let close_l = w_dip - CAPTION_BTN_W;
                let max_l = close_l - CAPTION_BTN_W;
                let min_l = max_l - CAPTION_BTN_W;
                if x_dip >= close_l {
                    return LRESULT(HTCLOSE as isize);
                }
                if x_dip >= max_l {
                    return LRESULT(HTMAXBUTTON as isize);
                }
                if x_dip >= min_l {
                    return LRESULT(HTMINBUTTON as isize);
                }
                let tabs_end = state_rc
                    .try_borrow()
                    .ok()
                    .map(|s| 8.0 + s.tabs.len() as f32 * (TAB_WIDTH + 4.0) + 34.0);
                if let Some(tabs_end) = tabs_end {
                    if x_dip <= tabs_end {
                        return LRESULT(HTCLIENT as isize);
                    }
                }
                return LRESULT(HTCAPTION as isize);
            }

            LRESULT(HTCLIENT as isize)
        }
        WM_NCLBUTTONDOWN => {
            let ht = wparam.0 as u32;
            if ht == HTMINBUTTON || ht == HTMAXBUTTON || ht == HTCLOSE {
                return LRESULT(0);
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_NCLBUTTONUP => {
            let ht = wparam.0 as u32;
            if ht == HTMINBUTTON {
                let _ = ShowWindow(hwnd, SW_MINIMIZE);
                return LRESULT(0);
            } else if ht == HTMAXBUTTON {
                let cmd = if IsZoomed(hwnd).as_bool() {
                    SW_RESTORE
                } else {
                    SW_MAXIMIZE
                };
                let _ = ShowWindow(hwnd, cmd);
                return LRESULT(0);
            } else if ht == HTCLOSE {
                let _ = PostMessageW(Some(hwnd), WM_CLOSE, WPARAM(0), LPARAM(0));
                return LRESULT(0);
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_SIZE => {
            let mut rc = RECT::default();
            let _ = GetClientRect(hwnd, &mut rc);
            let px_w = (rc.right - rc.left).max(1) as u32;
            let px_h = (rc.bottom - rc.top).max(1) as u32;
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                s.dpi = GetDpiForWindow(hwnd).max(96);
                let scale = s.dpi as f32 / 96.0;
                s.width_dip = px_w as f32 / scale;
                s.height_dip = px_h as f32 / scale;
                s.maximized = IsZoomed(hwnd).as_bool();
                if let Some(rt) = &s.rt {
                    rt.resize(px_w, px_h, s.dpi);
                }
            }
            let _ = InvalidateRect(Some(hwnd), None, false);
            LRESULT(0)
        }
        WM_DPICHANGED => {
            let new_dpi = (wparam.0 & 0xFFFF) as u32;
            let suggested = &*(lparam.0 as *const RECT);
            let _ = SetWindowPos(
                hwnd,
                None,
                suggested.left,
                suggested.top,
                suggested.right - suggested.left,
                suggested.bottom - suggested.top,
                SWP_NOZORDER | SWP_NOACTIVATE,
            );
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                s.dpi = new_dpi.max(96);
            }
            LRESULT(0)
        }
        WM_SETTINGCHANGE => {
            let (is_dark, accent) = query_system_theme();
            apply_dwm_frame(hwnd, is_dark);
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                s.theme = ThemeTokens::from_system(is_dark, accent);
            }
            let _ = InvalidateRect(Some(hwnd), None, false);
            LRESULT(0)
        }
        WM_PAINT => {
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                s.paint();
            }
            LRESULT(0)
        }
        WM_APP_WAKEUP => {
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                s.process_worker_events();
            }
            LRESULT(0)
        }
        WM_IME_STARTCOMPOSITION => {
            if let Ok(s) = state_rc.try_borrow() {
                s.update_ime_position();
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_IME_COMPOSITION => {
            let flags = lparam.0 as u32;
            if (flags & GCS_RESULTSTR.0) != 0 {
                let himc = ImmGetContext(hwnd);
                if !himc.is_invalid() && !himc.0.is_null() {
                    let bytes = ImmGetCompositionStringW(himc, GCS_RESULTSTR, None, 0);
                    if bytes > 0 {
                        let mut buf = vec![0u16; (bytes as usize) / 2];
                        let _ = ImmGetCompositionStringW(
                            himc,
                            GCS_RESULTSTR,
                            Some(buf.as_mut_ptr().cast()),
                            bytes as u32,
                        );
                        let committed = String::from_utf16_lossy(&buf);
                        if let Ok(mut s) = state_rc.try_borrow_mut() {
                            s.ime_comp_text.clear();
                            s.insert_text_at_cursor(&committed);
                        }
                        let _ = InvalidateRect(Some(hwnd), None, false);
                    }
                    let _ = ImmReleaseContext(hwnd, himc);
                }
                return LRESULT(0);
            }
            if (flags & GCS_COMPSTR.0) != 0 {
                let himc = ImmGetContext(hwnd);
                if !himc.is_invalid() && !himc.0.is_null() {
                    let bytes = ImmGetCompositionStringW(himc, GCS_COMPSTR, None, 0);
                    if bytes >= 0 {
                        let mut buf = vec![0u16; (bytes as usize) / 2];
                        if bytes > 0 {
                            let _ = ImmGetCompositionStringW(
                                himc,
                                GCS_COMPSTR,
                                Some(buf.as_mut_ptr().cast()),
                                bytes as u32,
                            );
                        }
                        if let Ok(mut s) = state_rc.try_borrow_mut() {
                            s.ime_comp_text = String::from_utf16_lossy(&buf);
                        }
                    }
                    let _ = ImmReleaseContext(hwnd, himc);
                }
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_IME_ENDCOMPOSITION => {
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                s.ime_comp_text.clear();
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_LBUTTONDOWN => {
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                let scale = s.dpi as f32 / 96.0;
                let x = signed_x(lparam) as f32 / scale;
                let y = signed_y(lparam) as f32 / scale;

                if y < TABBAR_H {
                    let mut clicked_tab = None;
                    let mut close_tab = None;
                    for i in 0..s.tabs.len() {
                        let x0 = 8.0 + i as f32 * (TAB_WIDTH + 4.0);
                        let x1 = x0 + TAB_WIDTH;
                        if x >= x0 && x <= x1 {
                            if x >= x1 - 24.0 {
                                close_tab = Some(i);
                            } else {
                                clicked_tab = Some(i);
                            }
                            break;
                        }
                    }
                    if let Some(ci) = close_tab {
                        if s.tabs.len() > 1 {
                            s.tabs.remove(ci);
                            if s.active_tab >= s.tabs.len() {
                                s.active_tab = s.tabs.len() - 1;
                            }
                        } else {
                            s.tabs[0] = EditorTab::new_untitled(s.next_tab_id);
                            s.next_tab_id += 1;
                        }
                        s.layout_cache.clear();
                    } else if let Some(ti) = clicked_tab {
                        s.active_tab = ti;
                        s.dragging_tab = Some(ti);
                        s.drag_start_x = x;
                        s.drag_start_y = y;
                        s.layout_cache.clear();
                        let _ = SetCapture(hwnd);
                    } else {
                        let plus_x = 8.0 + s.tabs.len() as f32 * (TAB_WIDTH + 4.0) + 2.0;
                        if x >= plus_x && x <= plus_x + 28.0 {
                            let id = s.next_tab_id;
                            s.next_tab_id += 1;
                            s.tabs.push(EditorTab::new_untitled(id));
                            s.active_tab = s.tabs.len() - 1;
                            s.layout_cache.clear();
                        }
                    }
                } else if s.show_find && (TABBAR_H..TABBAR_H + FINDBAR_H).contains(&y) {
                    if (12.0..=230.0).contains(&x) {
                        s.find_focus = FindFocus::Query;
                    } else if (240.0..=430.0).contains(&x) {
                        s.find_focus = FindFocus::Replace;
                    } else if (440.0..=482.0).contains(&x) {
                        s.find_regex = !s.find_regex;
                    } else if (490.0..=550.0).contains(&x) {
                        let q = s.find_query.clone();
                        let rx = s.find_regex;
                        let from = s.current_tab().cursor;
                        if let Some((ms, me)) = s.current_tab().buffer.find_next(&q, rx, from) {
                            let tab = s.current_tab_mut();
                            tab.anchor = ms;
                            tab.cursor = me;
                            s.ensure_cursor_visible();
                        } else {
                            s.status_note = "No match found".to_string();
                        }
                    } else if (558.0..=642.0).contains(&x) {
                        let q = s.find_query.clone();
                        let r = s.replace_query.clone();
                        let rx = s.find_regex;
                        let count = s.current_tab_mut().buffer.replace_all(&q, &r, rx);
                        s.layout_cache.clear();
                        s.status_note = format!("Replaced {count} occurrences");
                    }
                } else if s.current_tab().external_change_pending
                    && y >= (if s.show_find { TABBAR_H + FINDBAR_H } else { TABBAR_H })
                    && y < s.editor_top_dip()
                {
                    if (330.0..=400.0).contains(&x) {
                        s.reload_active_tab();
                    } else if (408.0..=478.0).contains(&x) {
                        s.current_tab_mut().external_change_pending = false;
                    }
                } else if y >= s.editor_bottom_dip() {
                    // Status bar quick toggles on right side
                    let rel_r = s.width_dip - x;
                    if rel_r < 85.0 {
                        let next_enc = s.current_tab().buffer.encoding.next();
                        s.current_tab_mut().buffer.encoding = next_enc;
                        s.current_tab_mut().buffer.dirty = true;
                    } else if rel_r < 145.0 {
                        let next_le = s.current_tab().buffer.line_ending.toggle();
                        s.current_tab_mut().buffer.convert_line_ending(next_le);
                        s.layout_cache.clear();
                    } else if rel_r < 225.0 {
                        s.word_wrap = !s.word_wrap;
                        s.rebuild_mono_format();
                    }
                } else if y >= s.editor_top_dip() && y < s.editor_bottom_dip() {
                    s.find_focus = FindFocus::None;
                    let off = s.hit_test_cursor_from_point(x, y);
                    let extend = is_shift_down();
                    let tab = s.current_tab_mut();
                    tab.cursor = off;
                    if !extend {
                        tab.anchor = off;
                    }
                    s.selecting_text = true;
                    let _ = SetCapture(hwnd);
                    let _ = LoadCursorW(None, IDC_IBEAM);
                }
                let _ = InvalidateRect(Some(hwnd), None, false);
            }
            LRESULT(0)
        }
        WM_MOUSEMOVE => {
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                let scale = s.dpi as f32 / 96.0;
                let x = signed_x(lparam) as f32 / scale;
                let y = signed_y(lparam) as f32 / scale;
                if let Some(di) = s.dragging_tab {
                    if (y - s.drag_start_y).abs() > 42.0 && s.tabs.len() > 1 {
                        s.dragging_tab = None;
                        let _ = ReleaseCapture();
                        s.tear_off_tab(di);
                        let _ = InvalidateRect(Some(hwnd), None, false);
                    } else {
                        let target = ((x - 8.0) / (TAB_WIDTH + 4.0)).floor().max(0.0) as usize;
                        let target = target.min(s.tabs.len().saturating_sub(1));
                        if target != di {
                            s.tabs.swap(di, target);
                            s.active_tab = target;
                            s.dragging_tab = Some(target);
                            let _ = InvalidateRect(Some(hwnd), None, false);
                        }
                    }
                } else if s.selecting_text {
                    let off = s.hit_test_cursor_from_point(x, y);
                    s.current_tab_mut().cursor = off;
                    let _ = InvalidateRect(Some(hwnd), None, false);
                }
            }
            LRESULT(0)
        }
        WM_LBUTTONUP => {
            let _ = ReleaseCapture();
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                s.dragging_tab = None;
                s.selecting_text = false;
            }
            LRESULT(0)
        }
        WM_CAPTURECHANGED => {
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                s.dragging_tab = None;
                s.selecting_text = false;
            }
            LRESULT(0)
        }
        WM_MOUSEWHEEL => {
            let delta = ((wparam.0 >> 16) as i16) as f32 / 120.0;
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                if is_ctrl_down() {
                    s.zoom = (s.zoom + delta * 0.1).clamp(0.5, 3.0);
                    s.rebuild_mono_format();
                } else {
                    let lines_delta = (-delta * 3.0).round() as isize;
                    let tab = s.current_tab_mut();
                    let max_l = tab.buffer.line_count().saturating_sub(1);
                    tab.scroll_line = (tab.scroll_line as isize + lines_delta)
                        .clamp(0, max_l as isize) as usize;
                }
                let _ = InvalidateRect(Some(hwnd), None, false);
            }
            LRESULT(0)
        }
        WM_MOUSEHWHEEL => {
            let delta = ((wparam.0 >> 16) as i16) as f32 / 120.0;
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                let tab = s.current_tab_mut();
                tab.scroll_x = (tab.scroll_x + delta * 36.0).max(0.0);
                let _ = InvalidateRect(Some(hwnd), None, false);
            }
            LRESULT(0)
        }
        WM_KEYDOWN => {
            let vk = wparam.0 as u16;
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                if is_ctrl_down() {
                    match vk as u8 {
                        b'N' => {
                            let id = s.next_tab_id;
                            s.next_tab_id += 1;
                            s.tabs.push(EditorTab::new_untitled(id));
                            s.active_tab = s.tabs.len() - 1;
                            s.layout_cache.clear();
                        }
                        b'O' => {
                            if let Ok(Some(p)) = prompt_open_file_dialog(hwnd) {
                                s.open_file_in_tab(p);
                            }
                        }
                        b'S' => s.save_active_tab(is_shift_down()),
                        b'W' => {
                            if s.tabs.len() > 1 {
                                let i = s.active_tab;
                                s.tabs.remove(i);
                                if s.active_tab >= s.tabs.len() {
                                    s.active_tab = s.tabs.len() - 1;
                                }
                                s.layout_cache.clear();
                            }
                        }
                        b'F' | b'H' => {
                            s.show_find = true;
                            s.find_focus = FindFocus::Query;
                        }
                        b'A' => {
                            let tab = s.current_tab_mut();
                            tab.anchor = 0;
                            tab.cursor = tab.buffer.total_bytes();
                        }
                        b'C' => {
                            if let Some((ss, se)) = s.current_tab().selection_range() {
                                let bytes = s.current_tab().buffer.slice_bytes(ss, se);
                                let text = String::from_utf8_lossy(&bytes);
                                let _ = copy_text_to_clipboard(Some(hwnd), &text);
                            }
                        }
                        b'X' => {
                            if let Some((ss, se)) = s.current_tab().selection_range() {
                                let bytes = s.current_tab().buffer.slice_bytes(ss, se);
                                let text = String::from_utf8_lossy(&bytes).into_owned();
                                let _ = copy_text_to_clipboard(Some(hwnd), &text);
                                let tab = s.current_tab_mut();
                                tab.cursor = tab.buffer.delete(ss, se);
                                tab.anchor = tab.cursor;
                                s.layout_cache.clear();
                            }
                        }
                        b'V' => {
                            if let Ok(Some(text)) = paste_text_from_clipboard(Some(hwnd)) {
                                if s.find_focus == FindFocus::Query {
                                    s.find_query.push_str(&text);
                                } else if s.find_focus == FindFocus::Replace {
                                    s.replace_query.push_str(&text);
                                } else {
                                    s.insert_text_at_cursor(&text);
                                }
                            }
                        }
                        b'Z' => {
                            if let Some(c) = s.current_tab_mut().buffer.undo() {
                                let tab = s.current_tab_mut();
                                tab.cursor = c;
                                tab.anchor = c;
                                s.layout_cache.clear();
                                s.ensure_cursor_visible();
                            }
                        }
                        b'Y' => {
                            if let Some(c) = s.current_tab_mut().buffer.redo() {
                                let tab = s.current_tab_mut();
                                tab.cursor = c;
                                tab.anchor = c;
                                s.layout_cache.clear();
                                s.ensure_cursor_visible();
                            }
                        }
                        0xBB | 0x6B => {
                            s.zoom = (s.zoom + 0.1).clamp(0.5, 3.0);
                            s.rebuild_mono_format();
                        }
                        0xBD | 0x6D => {
                            s.zoom = (s.zoom - 0.1).clamp(0.5, 3.0);
                            s.rebuild_mono_format();
                        }
                        b'0' => {
                            s.zoom = 1.0;
                            s.rebuild_mono_format();
                        }
                        _ => {}
                    }
                } else if s.find_focus != FindFocus::None {
                    if vk == VK_ESCAPE.0 {
                        s.show_find = false;
                        s.find_focus = FindFocus::None;
                    } else if vk == VK_BACK.0 {
                        match s.find_focus {
                            FindFocus::Query => {
                                s.find_query.pop();
                            }
                            FindFocus::Replace => {
                                s.replace_query.pop();
                            }
                            FindFocus::None => {}
                        }
                    } else if vk == VK_RETURN.0 {
                        let q = s.find_query.clone();
                        let rx = s.find_regex;
                        let from = s.current_tab().cursor;
                        if let Some((ms, me)) = s.current_tab().buffer.find_next(&q, rx, from) {
                            let tab = s.current_tab_mut();
                            tab.anchor = ms;
                            tab.cursor = me;
                            s.ensure_cursor_visible();
                        }
                    }
                } else {
                    let ext = is_shift_down();
                    match vk {
                        v if v == VK_BACK.0 => s.backspace(),
                        v if v == VK_DELETE.0 => s.delete_forward(),
                        v if v == VK_LEFT.0 => s.move_cursor_line_col(0, -1, ext),
                        v if v == VK_RIGHT.0 => s.move_cursor_line_col(0, 1, ext),
                        v if v == VK_UP.0 => s.move_cursor_line_col(-1, 0, ext),
                        v if v == VK_DOWN.0 => s.move_cursor_line_col(1, 0, ext),
                        v if v == VK_HOME.0 => {
                            let tab = s.current_tab_mut();
                            let (l, _) = tab.buffer.offset_to_line_col(tab.cursor);
                            let off = tab.buffer.line_col_to_offset(l, 0);
                            tab.cursor = off;
                            if !ext {
                                tab.anchor = off;
                            }
                        }
                        v if v == VK_END.0 => {
                            let tab = s.current_tab_mut();
                            let (l, _) = tab.buffer.offset_to_line_col(tab.cursor);
                            let len = tab.buffer.line_str(l).len();
                            let off = tab.buffer.line_col_to_offset(l, len);
                            tab.cursor = off;
                            if !ext {
                                tab.anchor = off;
                            }
                        }
                        v if v == VK_PRIOR.0 => {
                            let page = s.visible_lines_count() as isize;
                            s.move_cursor_line_col(-page, 0, ext);
                        }
                        v if v == VK_NEXT.0 => {
                            let page = s.visible_lines_count() as isize;
                            s.move_cursor_line_col(page, 0, ext);
                        }
                        v if v == VK_RETURN.0 => {
                            let nl = s.current_tab().buffer.line_ending.as_str().to_string();
                            s.insert_text_at_cursor(&nl);
                        }
                        v if v == VK_TAB.0 => s.insert_text_at_cursor("    "),
                        v if v == VK_ESCAPE.0 && s.show_find => {
                            s.show_find = false;
                        }
                        _ => {}
                    }
                }
                let _ = InvalidateRect(Some(hwnd), None, false);
            }
            LRESULT(0)
        }
        WM_CHAR => {
            if !is_ctrl_down() {
                if let Some(ch) = char::from_u32(wparam.0 as u32) {
                    if !ch.is_control() {
                        if let Ok(mut s) = state_rc.try_borrow_mut() {
                            match s.find_focus {
                                FindFocus::Query => s.find_query.push(ch),
                                FindFocus::Replace => s.replace_query.push(ch),
                                FindFocus::None => {
                                    let mut buf = [0u8; 4];
                                    let txt = ch.encode_utf8(&mut buf);
                                    s.insert_text_at_cursor(txt);
                                }
                            }
                            let _ = InvalidateRect(Some(hwnd), None, false);
                        }
                    }
                }
            }
            LRESULT(0)
        }
        WM_CLOSE => {
            if let Ok(s) = state_rc.try_borrow() {
                s.save_session();
            }
            let _ = DestroyWindow(hwnd);
            LRESULT(0)
        }
        WM_DESTROY => {
            if let Ok(mut s) = state_rc.try_borrow_mut() {
                s.alive.store(false, Ordering::Release);
                s.generation.fetch_add(1, Ordering::AcqRel);
                s.tabs.clear();
                s._ipc = None;
            }
            PostQuitMessage(0);
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    };
    result
}
