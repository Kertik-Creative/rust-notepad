pub mod clipboard;
pub mod dialogs;
pub mod ipc;
pub mod watcher;

use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;

use windows::Win32::Foundation::{RPC_E_CHANGED_MODE, S_FALSE, S_OK};
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};

pub fn to_wide_null(s: &OsStr) -> Vec<u16> {
    s.encode_wide().chain(std::iter::once(0)).collect()
}

pub struct StaComGuard {
    should_uninit: bool,
}

impl StaComGuard {
    pub fn init() -> Result<Self, String> {
        let hr = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
        if hr == S_OK || hr == S_FALSE {
            Ok(Self { should_uninit: true })
        } else if hr == RPC_E_CHANGED_MODE {
            Err("Current thread COM apartment mode is incompatible with STA.".to_string())
        } else {
            Err(format!("CoInitializeEx(COINIT_APARTMENTTHREADED) failed: {hr:?}"))
        }
    }
}

impl Drop for StaComGuard {
    fn drop(&mut self) {
        if self.should_uninit {
            unsafe { CoUninitialize() };
        }
    }
}
