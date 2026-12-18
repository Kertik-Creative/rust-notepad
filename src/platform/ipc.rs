use std::ffi::OsStr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::thread::{self, JoinHandle};

use serde::{Deserialize, Serialize};
use windows::Win32::Foundation::{
    CloseHandle, GetLastError, LocalFree, ERROR_IO_PENDING, ERROR_PIPE_BUSY,
    ERROR_PIPE_CONNECTED, HANDLE, HLOCAL, INVALID_HANDLE_VALUE, WAIT_OBJECT_0,
};
use windows::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows::Win32::Security::{
    GetTokenInformation, TokenUser, PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES, TOKEN_QUERY,
    TOKEN_USER,
};
use windows::Win32::Storage::FileSystem::{
    CreateFileW, ReadFile, WriteFile, FILE_ATTRIBUTE_NORMAL, FILE_FLAG_OVERLAPPED,
    FILE_GENERIC_WRITE, FILE_SHARE_NONE, OPEN_EXISTING, PIPE_ACCESS_INBOUND,
};
use windows::Win32::System::Pipes::{
    ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe, WaitNamedPipeW, PIPE_READMODE_BYTE,
    PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE, PIPE_UNLIMITED_INSTANCES, PIPE_WAIT,
};
use windows::Win32::System::Threading::{
    CreateEventW, GetCurrentProcess, OpenProcessToken, ResetEvent, WaitForSingleObject,
};
use windows::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};
use windows_core::{BOOL, PCWSTR, PWSTR};

use crate::platform::to_wide_null;

pub const DEFAULT_IPC_PIPE_NAME: &str = r"\\.\pipe\rust-notepad-ipc-v1";
const MAX_IPC_PAYLOAD_BYTES: usize = 512 * 1024;
const PIPE_WAIT_TIMEOUT_MS: u32 = 1500;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum NotepadIpcMessage {
    Activate,
    OpenFile(PathBuf),
    MergeTab {
        title: String,
        path: Option<PathBuf>,
        content: String,
    },
}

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

pub struct IpcServerHandle {
    pipe_name: String,
    shutdown: Arc<AtomicBool>,
    join_handle: Option<JoinHandle<()>>,
}

impl Drop for IpcServerHandle {
    fn drop(&mut self) {
        self.shutdown.store(true, Ordering::Release);
        let _ = open_pipe_client(&self.pipe_name);
        if let Some(handle) = self.join_handle.take() {
            let _ = handle.join();
        }
    }
}

pub fn try_send_ipc(msg: &NotepadIpcMessage) -> bool {
    try_send_ipc_to(DEFAULT_IPC_PIPE_NAME, msg)
}

pub fn try_send_ipc_to(pipe_name: &str, msg: &NotepadIpcMessage) -> bool {
    let Ok(payload) = serde_json::to_vec(msg) else {
        return false;
    };
    if payload.len() > MAX_IPC_PAYLOAD_BYTES {
        return false;
    }
    let Some(pipe) = open_pipe_client(pipe_name) else {
        return false;
    };
    let mut written: u32 = 0;
    let ok = unsafe { WriteFile(pipe.0, Some(&payload), Some(&mut written), None) }.is_ok();
    ok && written as usize == payload.len()
}

pub fn start_ipc_server(on_msg: Box<dyn Fn(NotepadIpcMessage) + Send>) -> IpcServerHandle {
    start_ipc_server_on(DEFAULT_IPC_PIPE_NAME, on_msg)
}

pub fn start_ipc_server_on(
    pipe_name: &str,
    on_msg: Box<dyn Fn(NotepadIpcMessage) + Send>,
) -> IpcServerHandle {
    let shutdown = Arc::new(AtomicBool::new(false));
    let thread_shutdown = Arc::clone(&shutdown);
    let thread_pipe_name = pipe_name.to_string();
    let (ready_tx, ready_rx) = mpsc::sync_channel::<bool>(1);

    let join_handle = thread::Builder::new()
        .name("rust-notepad-ipc-server".to_string())
        .spawn(move || {
            run_pipe_server(&thread_pipe_name, thread_shutdown, ready_tx, on_msg);
        })
        .expect("failed to spawn rust-notepad IPC server thread");

    let _ = ready_rx.recv();
    IpcServerHandle {
        pipe_name: pipe_name.to_string(),
        shutdown,
        join_handle: Some(join_handle),
    }
}

fn open_pipe_client(pipe_name: &str) -> Option<OwnedHandle> {
    let wide = to_wide_null(OsStr::new(pipe_name));
    for attempt in 0..3 {
        let handle = unsafe {
            CreateFileW(
                PCWSTR(wide.as_ptr()),
                FILE_GENERIC_WRITE.0,
                FILE_SHARE_NONE,
                None,
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL,
                None,
            )
        };
        match handle {
            Ok(h) if !h.is_invalid() && h != INVALID_HANDLE_VALUE => return Some(OwnedHandle(h)),
            _ => {
                let err = unsafe { GetLastError() };
                if err == ERROR_PIPE_BUSY && attempt < 2 {
                    let _ = unsafe { WaitNamedPipeW(PCWSTR(wide.as_ptr()), PIPE_WAIT_TIMEOUT_MS) };
                    continue;
                }
                return None;
            }
        }
    }
    None
}

fn current_user_sid_string() -> Option<String> {
    let mut token = HANDLE::default();
    if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) }.is_err() {
        return None;
    }
    let _token_guard = OwnedHandle(token);

    let mut needed = 0u32;
    let _ = unsafe { GetTokenInformation(token, TokenUser, None, 0, &mut needed) };
    if needed == 0 {
        return None;
    }
    let mut buf = vec![0u8; needed as usize];
    if unsafe {
        GetTokenInformation(
            token,
            TokenUser,
            Some(buf.as_mut_ptr().cast()),
            needed,
            &mut needed,
        )
    }
    .is_err()
    {
        return None;
    }

    let token_user = unsafe { &*(buf.as_ptr() as *const TOKEN_USER) };
    let mut sid_pwstr = PWSTR::null();
    if unsafe { ConvertSidToStringSidW(token_user.User.Sid, &mut sid_pwstr) }.is_err() {
        return None;
    }
    let sid_str = unsafe {
        let mut len = 0usize;
        while *sid_pwstr.0.add(len) != 0 {
            len += 1;
        }
        let s = String::from_utf16_lossy(std::slice::from_raw_parts(sid_pwstr.0, len));
        let _ = LocalFree(Some(HLOCAL(sid_pwstr.0 as *mut _)));
        s
    };
    Some(sid_str)
}

fn create_owner_only_sd() -> Option<PSECURITY_DESCRIPTOR> {
    let sid = current_user_sid_string()?;
    let sddl = format!("D:(A;;GA;;;{sid})");
    let wide = to_wide_null(OsStr::new(&sddl));
    let mut sd = PSECURITY_DESCRIPTOR::default();
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            PCWSTR(wide.as_ptr()),
            SDDL_REVISION_1,
            &mut sd,
            None,
        )
        .ok()?;
    }
    Some(sd)
}

fn run_pipe_server(
    pipe_name: &str,
    shutdown: Arc<AtomicBool>,
    ready_tx: mpsc::SyncSender<bool>,
    on_msg: Box<dyn Fn(NotepadIpcMessage) + Send>,
) {
    let wide_name = to_wide_null(OsStr::new(pipe_name));
    let sd = create_owner_only_sd();
    let mut sa = SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: sd.map(|s| s.0).unwrap_or(std::ptr::null_mut()),
        bInheritHandle: BOOL(0),
    };
    let sa_ptr = if sd.is_some() {
        Some(&mut sa as *mut SECURITY_ATTRIBUTES as *const SECURITY_ATTRIBUTES)
    } else {
        None
    };

    let pipe = unsafe {
        CreateNamedPipeW(
            PCWSTR(wide_name.as_ptr()),
            PIPE_ACCESS_INBOUND | FILE_FLAG_OVERLAPPED,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            PIPE_UNLIMITED_INSTANCES,
            0,
            MAX_IPC_PAYLOAD_BYTES as u32,
            0,
            sa_ptr,
        )
    };
    if let Some(sd) = sd {
        unsafe {
            let _ = LocalFree(Some(HLOCAL(sd.0)));
        }
    }

    if pipe == INVALID_HANDLE_VALUE {
        let _ = ready_tx.send(false);
        return;
    }
    let pipe = OwnedHandle(pipe);
    let Ok(event) = (unsafe { CreateEventW(None, true, false, None) }) else {
        let _ = ready_tx.send(false);
        return;
    };
    let event = OwnedHandle(event);
    let _ = ready_tx.send(true);

    while !shutdown.load(Ordering::Acquire) {
        let _ = unsafe { ResetEvent(event.0) };
        let mut overlapped = OVERLAPPED {
            hEvent: event.0,
            ..Default::default()
        };
        let connected = match unsafe { ConnectNamedPipe(pipe.0, Some(&mut overlapped)) } {
            Ok(()) => true,
            Err(_) => {
                let err = unsafe { GetLastError() };
                if err == ERROR_PIPE_CONNECTED {
                    true
                } else if err == ERROR_IO_PENDING {
                    let wait = unsafe { WaitForSingleObject(event.0, 250) };
                    if wait == WAIT_OBJECT_0 {
                        let mut bytes = 0u32;
                        unsafe { GetOverlappedResult(pipe.0, &overlapped, &mut bytes, false) }.is_ok()
                    } else {
                        unsafe {
                            let _ = CancelIoEx(pipe.0, Some(&overlapped));
                        }
                        false
                    }
                } else {
                    false
                }
            }
        };

        if !connected || shutdown.load(Ordering::Acquire) {
            let _ = unsafe { DisconnectNamedPipe(pipe.0) };
            continue;
        }

        let mut buf = vec![0u8; MAX_IPC_PAYLOAD_BYTES];
        let mut read_bytes = 0u32;
        if unsafe { ReadFile(pipe.0, Some(&mut buf), Some(&mut read_bytes), None) }.is_ok()
            && read_bytes > 0
        {
            if let Ok(msg) = serde_json::from_slice::<NotepadIpcMessage>(&buf[..read_bytes as usize]) {
                on_msg(msg);
            }
        }
        let _ = unsafe { DisconnectNamedPipe(pipe.0) };
    }
}
