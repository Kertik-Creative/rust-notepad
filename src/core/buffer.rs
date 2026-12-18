use std::path::Path;
use std::sync::Arc;

use regex::RegexBuilder;

use crate::core::encoding::{
    decode_bytes, detect_encoding, detect_line_ending, encode_text, LineEnding, TextEncoding,
};
use crate::core::mmap::MappedFile;

#[derive(Clone)]
enum Backing {
    Empty,
    #[allow(dead_code)]
    Owned(Arc<String>),
    Mapped {
        file: Arc<MappedFile>,
        bom_len: usize,
    },
}

impl Backing {
    fn as_bytes(&self) -> &[u8] {
        match self {
            Self::Empty => &[],
            Self::Owned(s) => s.as_bytes(),
            Self::Mapped { file, bom_len } => &file.as_bytes()[*bom_len..],
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PieceSource {
    Original,
    Add,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Piece {
    source: PieceSource,
    start: usize,
    len: usize,
}

#[derive(Debug, Clone)]
struct UndoEntry {
    pieces: Vec<Piece>,
    total_bytes: usize,
    cursor: usize,
}

/// High-performance Piece Table + Virtualized Line Index text buffer.
/// Opens 100 MB+ memory-mapped files in milliseconds without copying the file into RAM.
#[derive(Clone)]
pub struct TextBuffer {
    original: Backing,
    add_buf: String,
    pieces: Vec<Piece>,
    total_bytes: usize,
    line_starts: Vec<usize>,
    fully_indexed: bool,
    pub encoding: TextEncoding,
    pub line_ending: LineEnding,
    pub dirty: bool,
    undo_stack: Vec<UndoEntry>,
    redo_stack: Vec<UndoEntry>,
}

impl Default for TextBuffer {
    fn default() -> Self {
        Self::new_empty()
    }
}

impl TextBuffer {
    pub fn new_empty() -> Self {
        Self {
            original: Backing::Empty,
            add_buf: String::new(),
            pieces: Vec::new(),
            total_bytes: 0,
            line_starts: vec![0],
            fully_indexed: true,
            encoding: TextEncoding::Utf8,
            line_ending: LineEnding::Crlf,
            dirty: false,
            undo_stack: Vec::new(),
            redo_stack: Vec::new(),
        }
    }

    pub fn from_string(text: String) -> Self {
        let line_ending = detect_line_ending(&text[..text.len().min(4096)]);
        let len = text.len();
        let pieces = if len > 0 {
            vec![Piece {
                source: PieceSource::Add,
                start: 0,
                len,
            }]
        } else {
            Vec::new()
        };
        let mut buf = Self {
            original: Backing::Empty,
            add_buf: text,
            pieces,
            total_bytes: len,
            line_starts: vec![0],
            fully_indexed: true,
            encoding: TextEncoding::Utf8,
            line_ending,
            dirty: false,
            undo_stack: Vec::new(),
            redo_stack: Vec::new(),
        };
        buf.rebuild_line_index_full();
        buf
    }

    /// Opens a file with `CreateFileMappingW` / `MapViewOfFile`.
    /// Indexes the first 4,096 lines immediately; call `compute_remaining_line_index()` on a
    /// worker thread if `!buf.is_fully_indexed()`.
    pub fn open_mapped(path: &Path) -> Result<Self, String> {
        let Some(mapped) = MappedFile::open(path)? else {
            return Ok(Self::new_empty());
        };

        let raw = mapped.as_bytes();
        let (encoding, bom_len) = detect_encoding(raw);
        let content_bytes = &raw[bom_len..];

        if matches!(encoding, TextEncoding::Utf16Le | TextEncoding::Utf16Be) {
            let decoded = decode_bytes(content_bytes, encoding);
            let mut buf = Self::from_string(decoded);
            buf.encoding = encoding;
            return Ok(buf);
        }

        let sample_len = content_bytes.len().min(4096);
        let sample_str = String::from_utf8_lossy(&content_bytes[..sample_len]);
        let line_ending = detect_line_ending(&sample_str);

        let total_bytes = content_bytes.len();
        let mut line_starts = vec![0usize];
        let mut scanned = 0usize;
        for (i, &b) in content_bytes.iter().enumerate() {
            if b == b'\n' {
                line_starts.push(i + 1);
                if line_starts.len() >= 4096 {
                    scanned = i + 1;
                    break;
                }
            }
            scanned = i + 1;
        }
        let fully_indexed = scanned >= total_bytes;

        let pieces = if total_bytes > 0 {
            vec![Piece {
                source: PieceSource::Original,
                start: 0,
                len: total_bytes,
            }]
        } else {
            Vec::new()
        };

        Ok(Self {
            original: Backing::Mapped {
                file: Arc::new(mapped),
                bom_len,
            },
            add_buf: String::new(),
            pieces,
            total_bytes,
            line_starts,
            fully_indexed,
            encoding,
            line_ending,
            dirty: false,
            undo_stack: Vec::new(),
            redo_stack: Vec::new(),
        })
    }

    pub fn is_fully_indexed(&self) -> bool {
        self.fully_indexed
    }

    pub fn total_bytes(&self) -> usize {
        self.total_bytes
    }

    pub fn line_count(&self) -> usize {
        self.line_starts.len().max(1)
    }

    /// Scans the full original mapped buffer on a background thread (only valid when unedited).
    pub fn scan_mapped_line_starts(&self) -> Option<Vec<usize>> {
        let bytes = self.original.as_bytes();
        let mut starts = Vec::with_capacity((bytes.len() / 64).max(16));
        starts.push(0);
        for (i, &b) in bytes.iter().enumerate() {
            if b == b'\n' {
                starts.push(i + 1);
            }
        }
        Some(starts)
    }

    pub fn apply_background_line_starts(&mut self, starts: Vec<usize>) {
        if !self.dirty && self.add_buf.is_empty() && !starts.is_empty() {
            self.line_starts = starts;
            self.fully_indexed = true;
        }
    }

    fn piece_bytes(&self, p: &Piece) -> &[u8] {
        match p.source {
            PieceSource::Original => &self.original.as_bytes()[p.start..p.start + p.len],
            PieceSource::Add => &self.add_buf.as_bytes()[p.start..p.start + p.len],
        }
    }

    fn rebuild_line_index_full(&mut self) {
        let mut starts = Vec::with_capacity(self.line_starts.len().max(16));
        starts.push(0);
        let mut offset = 0usize;
        for p in &self.pieces {
            let bytes = match p.source {
                PieceSource::Original => &self.original.as_bytes()[p.start..p.start + p.len],
                PieceSource::Add => &self.add_buf.as_bytes()[p.start..p.start + p.len],
            };
            for (i, &b) in bytes.iter().enumerate() {
                if b == b'\n' {
                    starts.push(offset + i + 1);
                }
            }
            offset += p.len;
        }
        self.line_starts = starts;
        self.fully_indexed = true;
    }

    /// Extracts bytes in `[start, end)` across pieces.
    pub fn slice_bytes(&self, start: usize, end: usize) -> Vec<u8> {
        let s = start.min(self.total_bytes);
        let e = end.min(self.total_bytes);
        if s >= e {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(e - s);
        let mut pos = 0usize;
        for p in &self.pieces {
            let p_end = pos + p.len;
            if p_end <= s {
                pos = p_end;
                continue;
            }
            if pos >= e {
                break;
            }
            let local_s = s.saturating_sub(pos);
            let local_e = (e - pos).min(p.len);
            out.extend_from_slice(&self.piece_bytes(p)[local_s..local_e]);
            pos = p_end;
        }
        out
    }

    /// Returns the `line_idx`-th line without trailing `\r` or `\n`.
    pub fn line_str(&self, line_idx: usize) -> String {
        if line_idx >= self.line_starts.len() {
            return String::new();
        }
        let start = self.line_starts[line_idx];
        let end = if line_idx + 1 < self.line_starts.len() {
            self.line_starts[line_idx + 1]
        } else {
            self.total_bytes
        };
        let mut bytes = self.slice_bytes(start, end);
        while bytes.last().is_some_and(|&b| b == b'\n' || b == b'\r') {
            bytes.pop();
        }
        String::from_utf8_lossy(&bytes).into_owned()
    }

    /// Returns `(line_idx, byte_offset_within_line)` for a global byte offset.
    pub fn offset_to_line_col(&self, offset: usize) -> (usize, usize) {
        let off = offset.min(self.total_bytes);
        let idx = match self.line_starts.binary_search(&off) {
            Ok(i) => i,
            Err(i) => i.saturating_sub(1),
        };
        let line_start = self.line_starts[idx];
        (idx, off.saturating_sub(line_start))
    }

    pub fn line_col_to_offset(&self, line_idx: usize, col_bytes: usize) -> usize {
        if self.line_starts.is_empty() {
            return 0;
        }
        let li = line_idx.min(self.line_starts.len() - 1);
        let start = self.line_starts[li];
        let raw_end = if li + 1 < self.line_starts.len() {
            self.line_starts[li + 1]
        } else {
            self.total_bytes
        };
        let line_bytes = self.slice_bytes(start, raw_end);
        let mut content_len = line_bytes.len();
        while content_len > 0 && (line_bytes[content_len - 1] == b'\n' || line_bytes[content_len - 1] == b'\r') {
            content_len -= 1;
        }
        let clamped_col = col_bytes.min(content_len);
        // Snap to UTF-8 char boundary
        let s = String::from_utf8_lossy(&line_bytes[..content_len]);
        let mut boundary = clamped_col.min(s.len());
        while boundary > 0 && !s.is_char_boundary(boundary) {
            boundary -= 1;
        }
        start + boundary
    }

    fn push_undo(&mut self, cursor: usize) {
        self.undo_stack.push(UndoEntry {
            pieces: self.pieces.clone(),
            total_bytes: self.total_bytes,
            cursor,
        });
        self.redo_stack.clear();
    }

    pub fn insert(&mut self, offset: usize, text: &str) -> usize {
        if text.is_empty() {
            return offset;
        }
        let off = offset.min(self.total_bytes);
        self.push_undo(off);

        let add_start = self.add_buf.len();
        self.add_buf.push_str(text);
        let new_piece = Piece {
            source: PieceSource::Add,
            start: add_start,
            len: text.len(),
        };

        let mut new_pieces = Vec::with_capacity(self.pieces.len() + 2);
        let mut pos = 0usize;
        let mut inserted = false;

        for p in &self.pieces {
            let p_end = pos + p.len;
            if !inserted && off <= p_end {
                let split = off - pos;
                if split > 0 {
                    new_pieces.push(Piece {
                        source: p.source,
                        start: p.start,
                        len: split,
                    });
                }
                new_pieces.push(new_piece);
                inserted = true;
                if split < p.len {
                    new_pieces.push(Piece {
                        source: p.source,
                        start: p.start + split,
                        len: p.len - split,
                    });
                }
            } else {
                new_pieces.push(*p);
            }
            pos = p_end;
        }
        if !inserted {
            new_pieces.push(new_piece);
        }

        self.pieces = new_pieces;
        self.total_bytes += text.len();
        self.dirty = true;
        self.rebuild_line_index_full();
        off + text.len()
    }

    pub fn delete(&mut self, start: usize, end: usize) -> usize {
        let s = start.min(end).min(self.total_bytes);
        let e = start.max(end).min(self.total_bytes);
        if s == e {
            return s;
        }
        self.push_undo(e);

        let mut new_pieces = Vec::with_capacity(self.pieces.len());
        let mut pos = 0usize;
        for p in &self.pieces {
            let p_end = pos + p.len;
            if p_end <= s || pos >= e {
                new_pieces.push(*p);
            } else {
                if pos < s {
                    new_pieces.push(Piece {
                        source: p.source,
                        start: p.start,
                        len: s - pos,
                    });
                }
                if p_end > e {
                    let skip = e - pos;
                    new_pieces.push(Piece {
                        source: p.source,
                        start: p.start + skip,
                        len: p_end - e,
                    });
                }
            }
            pos = p_end;
        }

        self.pieces = new_pieces;
        self.total_bytes -= e - s;
        self.dirty = true;
        self.rebuild_line_index_full();
        s
    }

    pub fn undo(&mut self) -> Option<usize> {
        let entry = self.undo_stack.pop()?;
        self.redo_stack.push(UndoEntry {
            pieces: std::mem::replace(&mut self.pieces, entry.pieces),
            total_bytes: std::mem::replace(&mut self.total_bytes, entry.total_bytes),
            cursor: entry.cursor,
        });
        self.dirty = true;
        self.rebuild_line_index_full();
        Some(entry.cursor)
    }

    pub fn redo(&mut self) -> Option<usize> {
        let entry = self.redo_stack.pop()?;
        self.undo_stack.push(UndoEntry {
            pieces: std::mem::replace(&mut self.pieces, entry.pieces),
            total_bytes: std::mem::replace(&mut self.total_bytes, entry.total_bytes),
            cursor: entry.cursor,
        });
        self.dirty = true;
        self.rebuild_line_index_full();
        Some(entry.cursor)
    }

    pub fn to_full_string(&self) -> String {
        let bytes = self.slice_bytes(0, self.total_bytes);
        String::from_utf8_lossy(&bytes).into_owned()
    }

    pub fn save_to_path(&mut self, path: &Path) -> Result<(), String> {
        let text = self.to_full_string();
        let encoded = encode_text(&text, self.encoding);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("Failed to create directory: {e}"))?;
        }
        std::fs::write(path, encoded).map_err(|e| format!("Failed to save {}: {e}", path.display()))?;
        self.dirty = false;
        Ok(())
    }

    /// Finds the next match `(start_byte, end_byte)` from `from_offset`.
    pub fn find_next(&self, query: &str, use_regex: bool, from_offset: usize) -> Option<(usize, usize)> {
        if query.is_empty() || self.total_bytes == 0 {
            return None;
        }
        let text = self.to_full_string();
        let start = from_offset.min(text.len());
        if use_regex {
            let re = RegexBuilder::new(query).case_insensitive(true).build().ok()?;
            if let Some(m) = re.find_at(&text, start) {
                return Some((m.start(), m.end()));
            }
            if start > 0 {
                if let Some(m) = re.find(&text[..start]) {
                    return Some((m.start(), m.end()));
                }
            }
            None
        } else {
            let lower_text = text.to_lowercase();
            let lower_q = query.to_lowercase();
            if let Some(rel) = lower_text[start..].find(&lower_q) {
                let s = start + rel;
                return Some((s, s + lower_q.len()));
            }
            if start > 0 {
                if let Some(s) = lower_text[..start].find(&lower_q) {
                    return Some((s, s + lower_q.len()));
                }
            }
            None
        }
    }

    pub fn replace_all(&mut self, query: &str, replacement: &str, use_regex: bool) -> usize {
        if query.is_empty() {
            return 0;
        }
        let text = self.to_full_string();
        let (new_text, count) = if use_regex {
            let Ok(re) = RegexBuilder::new(query).case_insensitive(true).build() else {
                return 0;
            };
            let count = re.find_iter(&text).count();
            if count == 0 {
                return 0;
            }
            (re.replace_all(&text, replacement).into_owned(), count)
        } else {
            let count = text.matches(query).count();
            if count == 0 {
                return 0;
            }
            (text.replace(query, replacement), count)
        };
        self.push_undo(0);
        let add_start = self.add_buf.len();
        self.add_buf.push_str(&new_text);
        self.pieces = if new_text.is_empty() {
            Vec::new()
        } else {
            vec![Piece {
                source: PieceSource::Add,
                start: add_start,
                len: new_text.len(),
            }]
        };
        self.total_bytes = new_text.len();
        self.dirty = true;
        self.rebuild_line_index_full();
        count
    }

    pub fn convert_line_ending(&mut self, target: LineEnding) {
        if self.line_ending == target {
            return;
        }
        let text = self.to_full_string();
        let normalized = text.replace("\r\n", "\n");
        let converted = match target {
            LineEnding::Lf => normalized,
            LineEnding::Crlf => normalized.replace('\n', "\r\n"),
        };
        self.push_undo(0);
        let add_start = self.add_buf.len();
        self.add_buf.push_str(&converted);
        self.pieces = if converted.is_empty() {
            Vec::new()
        } else {
            vec![Piece {
                source: PieceSource::Add,
                start: add_start,
                len: converted.len(),
            }]
        };
        self.total_bytes = converted.len();
        self.line_ending = target;
        self.dirty = true;
        self.rebuild_line_index_full();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn piece_table_insert_delete_undo_redo() {
        let mut buf = TextBuffer::from_string("Hello World".to_string());
        let c = buf.insert(5, " Rust");
        assert_eq!(c, 10);
        assert_eq!(buf.to_full_string(), "Hello Rust World");
        let c2 = buf.delete(0, 6);
        assert_eq!(c2, 0);
        assert_eq!(buf.to_full_string(), "Rust World");
        assert!(buf.undo().is_some());
        assert_eq!(buf.to_full_string(), "Hello Rust World");
        assert!(buf.undo().is_some());
        assert_eq!(buf.to_full_string(), "Hello World");
        assert!(buf.redo().is_some());
        assert_eq!(buf.to_full_string(), "Hello Rust World");
    }

    #[test]
    fn huge_100mb_mapped_file_opens_and_indexes_fast() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("huge_100mb.log");
        {
            use std::io::Write;
            let file = std::fs::File::create(&path).expect("create");
            let mut writer = std::io::BufWriter::with_capacity(1024 * 1024, file);
            let line = b"2026-12-18T14:00:00Z INFO rust-notepad huge file benchmark line 0123456789abcdef\r\n";
            let repeats = (105 * 1024 * 1024) / line.len();
            for _ in 0..repeats {
                writer.write_all(line).expect("write");
            }
            writer.flush().expect("flush");
        }

        let t0 = std::time::Instant::now();
        let mut buf = TextBuffer::open_mapped(&path).expect("open_mapped");
        let open_elapsed = t0.elapsed();
        assert!(open_elapsed.as_millis() < 250, "open_mapped took {open_elapsed:?}");
        assert!(buf.total_bytes() >= 100 * 1024 * 1024);
        assert!(buf.line_count() >= 4096);

        let starts = buf.scan_mapped_line_starts().expect("scan");
        buf.apply_background_line_starts(starts);
        assert!(buf.is_fully_indexed());
        assert!(buf.line_count() > 1_000_000);
        assert!(buf.line_str(500_000).contains("rust-notepad"));
    }
}
