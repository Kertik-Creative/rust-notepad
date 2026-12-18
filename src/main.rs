#![windows_subsystem = "windows"]

use std::path::PathBuf;

use rust_notepad::platform::ipc::{try_send_ipc, NotepadIpcMessage};
use rust_notepad::ui::window::run_notepad_app;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let new_window = args.iter().any(|a| a == "--new-window");
    let smoke_ms = args
        .windows(2)
        .find(|w| w[0] == "--smoke-exit-ms")
        .and_then(|w| w[1].parse::<u64>().ok());

    let mut files = Vec::new();
    let mut skip_next = false;
    for arg in args.iter().skip(1) {
        if skip_next {
            skip_next = false;
            continue;
        }
        if arg == "--smoke-exit-ms" {
            skip_next = true;
            continue;
        }
        if arg.starts_with("--") {
            continue;
        }
        files.push(PathBuf::from(arg));
    }

    if !new_window && smoke_ms.is_none() {
        if files.is_empty() {
            if try_send_ipc(&NotepadIpcMessage::Activate) {
                return;
            }
        } else {
            let mut forwarded_any = false;
            for f in &files {
                if try_send_ipc(&NotepadIpcMessage::OpenFile(f.clone())) {
                    forwarded_any = true;
                }
            }
            if forwarded_any {
                return;
            }
        }
    }

    if let Err(err) = run_notepad_app(files, !new_window, smoke_ms) {
        let msg: Vec<u16> = format!("Rust Notepad failed to start:\n\n{err}\0")
            .encode_utf16()
            .collect();
        let title: Vec<u16> = "Rust Notepad Error\0".encode_utf16().collect();
        unsafe {
            windows::Win32::UI::WindowsAndMessaging::MessageBoxW(
                None,
                windows::core::PCWSTR(msg.as_ptr()),
                windows::core::PCWSTR(title.as_ptr()),
                windows::Win32::UI::WindowsAndMessaging::MB_OK
                    | windows::Win32::UI::WindowsAndMessaging::MB_ICONERROR,
            );
        }
    }
}
