# Rust Notepad

A native Windows text editor written in Rust using Win32, Direct2D, and DirectWrite, featuring a piece-table buffer and memory-mapped huge-file support.

## Download

Prebuilt Windows binaries (`rust-notepad.exe` and the `rust-notepad-setup.exe` per-user installer) are available on the [GitHub Releases](https://github.com/Kertik-Creative/rust-notepad/releases) page.

## Features

- **Native Win32 + Direct2D / DirectWrite UI**: Hardware-accelerated text rendering, custom dark title/tab bar, and HiDPI awareness.
- **Multi-Tab & Single-Instance IPC**: Opens files in existing windows over a named pipe by default, or in a separate window with `--new-window`.
- **Piece-Table Editing**: Fast insert/delete with undo/redo, Find & Replace (plain text and `regex`), and configurable tab/wrap/zoom state.
- **Encodings & Line Endings**: Detects and round-trips UTF-8, UTF-8 with BOM, UTF-16 LE, and UTF-16 BE, plus LF / CRLF line endings.
- **External Change Detection & Session Restore**: Watches open files for external modifications with an in-editor reload prompt and persists open session state.

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `Ctrl+N` | New tab |
| `Ctrl+O` | Open file |
| `Ctrl+S` | Save |
| `Ctrl+Shift+S` | Save As |
| `Ctrl+W` | Close active tab |
| `Ctrl+F` / `Ctrl+H` | Find / Replace |
| `Ctrl+Z` / `Ctrl+Y` | Undo / Redo |
| `Ctrl+Wheel` / `Ctrl+Plus` / `Ctrl+Minus` / `Ctrl+0` | Zoom in / out / reset |

## Huge-File `mmap` Architecture

1. **Zero-Copy File Mapping (`src/core/mmap.rs`)**: Non-empty files are mapped read-only into the process address space via Win32 `CreateFileW`, `CreateFileMappingW`, and `MapViewOfFile` (`MappedFile`).
2. **Piece-Table Backing (`src/core/buffer.rs`)**: `TextBuffer` references the immutable mapped slice (`Backing::Mapped`) alongside an append-only edit buffer (`add_buffer`), avoiding full-file copies in memory.
3. **Asynchronous Line Indexing (`src/ui/window.rs`)**: Opening a file spawns a background worker that scans line-start offsets and sends `WorkerEvent::LineIndexReady` back to the UI thread, keeping the editor responsive on 100 MB+ files.

## Build & Test

> Build the main binary before building or linting the `installer` feature, because `rust-notepad-setup.exe` embeds `target\release\rust-notepad.exe` via `include_bytes!`.

```powershell
# Build release editor binary
cargo build --release

# Build self-contained per-user installer (requires target\release\rust-notepad.exe)
cargo build --release --features installer

# Run release unit tests (including the 100 MB+ mmap benchmark test)
cargo test --release

# Run Clippy with warnings denied
cargo clippy --all-targets -- -D warnings
cargo clippy --all-targets --features installer -- -D warnings
```

### Live Smoke Test

```powershell
.\target\release\rust-notepad.exe --smoke-exit-ms 1200
```

## Installer Usage

`target\release\rust-notepad-setup.exe` installs per-user into `%LOCALAPPDATA%\Programs\Rust Notepad\` without requiring administrator privileges, creates Start Menu and optional Desktop shortcuts, and registers Windows `Uninstall` and `App Paths` entries under `HKEY_CURRENT_USER`.

```powershell
# Interactive install
.\target\release\rust-notepad-setup.exe

# Silent install without Desktop shortcut
.\target\release\rust-notepad-setup.exe --silent --no-desktop

# Silent uninstall
"$env:LOCALAPPDATA\Programs\Rust Notepad\uninstall.exe" --uninstall --silent
```

Supported flags:
- `--silent` (`/s`, `-s`): Suppresses confirmation and completion dialogs.
- `--no-desktop`: Skips creating the Desktop shortcut.
- `--launch`: Launches `rust-notepad.exe` after installation completes.
- `--uninstall` (`/uninstall`): Removes installed binaries, shortcuts, and registry entries.
