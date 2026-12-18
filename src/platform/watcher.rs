use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};

use windows::core::PCWSTR;
use windows::Win32::Foundation::{CloseHandle, HANDLE, INVALID_HANDLE_VALUE, WAIT_OBJECT_0};
use windows::Win32::Storage::FileSystem::{
    CreateFileW, ReadDirectoryChangesW, FILE_ACTION_MODIFIED, FILE_ACTION_RENAMED_NEW_NAME,
    FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OVERLAPPED, FILE_LIST_DIRECTORY, FILE_NOTIFY_CHANGE_LAST_WRITE,
    FILE_NOTIFY_CHANGE_SIZE, FILE_NOTIFY_INFORMATION, FILE_SHARE_DELETE, FILE_SHARE_READ,
    FILE_SHARE_WRITE, OPEN_EXISTING,
};
use windows::Win32::System::Threading::{CreateEventW, ResetEvent, SetEvent, WaitForSingleObject};
use windows::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};

use crate::platform::to_wide_null;

struct OwnedHandle(HANDLE);

impl Drop for OwnedHandle {
    fn drop(&mut self) {
        if !self.0.is_invalid() && self.0 != INVALID_HANDLE_VALUE {
            unsafe {
                let _ = CloseHandle(self.0);
            }
        }
    }
}

/// Watches a single file's parent directory using `ReadDirectoryChangesW` for external edits.
pub struct FileChangeWatcher {
    shutdown: Arc<AtomicBool>,
    wake_event: HANDLE,
    join_handle: Option<JoinHandle<()>>,
}

impl FileChangeWatcher {
    pub fn watch(
        file_path: PathBuf,
        on_changed: Box<dyn Fn(PathBuf) + Send>,
    ) -> Option<Self> {
        let parent = file_path.parent()?.to_path_buf();
        let file_name = file_path.file_name()?.to_os_string();
        let shutdown = Arc::new(AtomicBool::new(false));
        let wake_event = unsafe { CreateEventW(None, true, false, None) }.ok()?;
        let wake_raw = wake_event.0 as isize;
        let thread_shutdown = Arc::clone(&shutdown);

        let join_handle = thread::Builder::new()
            .name("rust-notepad-watcher".to_string())
            .spawn(move || {
                run_watcher(
                    &parent,
                    &file_name,
                    &file_path,
                    thread_shutdown,
                    HANDLE(wake_raw as *mut _),
                    on_changed,
                );
            })
            .ok()?;

        Some(Self {
            shutdown,
            wake_event,
            join_handle: Some(join_handle),
        })
    }
}

impl Drop for FileChangeWatcher {
    fn drop(&mut self) {
        self.shutdown.store(true, Ordering::Release);
        unsafe {
            let _ = SetEvent(self.wake_event);
        }
        if let Some(h) = self.join_handle.take() {
            let _ = h.join();
        }
        unsafe {
            let _ = CloseHandle(self.wake_event);
        }
    }
}

fn run_watcher(
    dir: &Path,
    target_name: &std::ffi::OsStr,
    full_path: &Path,
    shutdown: Arc<AtomicBool>,
    wake_event: HANDLE,
    on_changed: Box<dyn Fn(PathBuf)>,
) {
    let dir_w = to_wide_null(dir.as_os_str());
    let Ok(dir_handle) = (unsafe {
        CreateFileW(
            PCWSTR(dir_w.as_ptr()),
            FILE_LIST_DIRECTORY.0,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            None,
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED,
            None,
        )
    }) else {
        return;
    };
    if dir_handle == INVALID_HANDLE_VALUE {
        return;
    }
    let dir_guard = OwnedHandle(dir_handle);

    let mut buffer = vec![0u8; 16 * 1024];
    let target_lower = target_name.to_string_lossy().to_ascii_lowercase();

    while !shutdown.load(Ordering::Acquire) {
        let _ = unsafe { ResetEvent(wake_event) };
        let mut overlapped = OVERLAPPED {
            hEvent: wake_event,
            ..Default::default()
        };
        let mut bytes_returned = 0u32;
        let ok = unsafe {
            ReadDirectoryChangesW(
                dir_guard.0,
                buffer.as_mut_ptr().cast(),
                buffer.len() as u32,
                false,
                FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE,
                Some(&mut bytes_returned),
                Some(&mut overlapped),
                None,
            )
        };
        if ok.is_err() {
            break;
        }

        loop {
            if shutdown.load(Ordering::Acquire) {
                unsafe {
                    let _ = CancelIoEx(dir_guard.0, Some(&overlapped));
                }
                return;
            }
            let wait = unsafe { WaitForSingleObject(wake_event, 300) };
            if wait == WAIT_OBJECT_0 {
                if shutdown.load(Ordering::Acquire) {
                    unsafe {
                        let _ = CancelIoEx(dir_guard.0, Some(&overlapped));
                    }
                    return;
                }
                let mut transferred = 0u32;
                if unsafe { GetOverlappedResult(dir_guard.0, &overlapped, &mut transferred, false) }
                    .is_ok()
                    && transferred > 0
                {
                    let mut offset = 0usize;
                    while offset < transferred as usize {
                        let info = unsafe {
                            &*(buffer.as_ptr().add(offset) as *const FILE_NOTIFY_INFORMATION)
                        };
                        let name_len = (info.FileNameLength as usize) / 2;
                        let name_slice = unsafe {
                            std::slice::from_raw_parts(info.FileName.as_ptr(), name_len)
                        };
                        let name = String::from_utf16_lossy(name_slice).to_ascii_lowercase();
                        if name == target_lower
                            && (info.Action == FILE_ACTION_MODIFIED
                                || info.Action == FILE_ACTION_RENAMED_NEW_NAME)
                        {
                            on_changed(full_path.to_path_buf());
                            break;
                        }
                        if info.NextEntryOffset == 0 {
                            break;
                        }
                        offset += info.NextEntryOffset as usize;
                    }
                }
                break;
            }
        }
    }
}
