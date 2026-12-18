use std::ffi::OsStr;
use std::path::PathBuf;

use windows::core::{w, HRESULT, PCWSTR};
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::{CoCreateInstance, CoTaskMemFree, CLSCTX_INPROC_SERVER};
use windows::Win32::UI::Shell::Common::COMDLG_FILTERSPEC;
use windows::Win32::UI::Shell::{
    FileOpenDialog, FileSaveDialog, IFileOpenDialog, IFileSaveDialog, FOS_FILEMUSTEXIST,
    FOS_OVERWRITEPROMPT, FOS_PATHMUSTEXIST, SIGDN_FILESYSPATH,
};

use crate::platform::{to_wide_null, StaComGuard};

pub fn prompt_open_file_dialog(owner: HWND) -> Result<Option<PathBuf>, String> {
    let _com = StaComGuard::init()?;
    let dialog: IFileOpenDialog =
        unsafe { CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER) }
            .map_err(|e| format!("CoCreateInstance(FileOpenDialog) failed: {e}"))?;

    let filters = [
        COMDLG_FILTERSPEC {
            pszName: w!("Text & Code Files (*.txt;*.log;*.md;*.rs;*.json)"),
            pszSpec: w!("*.txt;*.log;*.md;*.rs;*.json;*.toml;*.yaml;*.xml"),
        },
        COMDLG_FILTERSPEC {
            pszName: w!("All Files (*.*)"),
            pszSpec: w!("*.*"),
        },
    ];
    unsafe {
        let _ = dialog.SetFileTypes(&filters);
        let _ = dialog.SetOptions(FOS_FILEMUSTEXIST | FOS_PATHMUSTEXIST);
    }

    match unsafe { dialog.Show(Some(owner)) } {
        Ok(()) => {}
        Err(e) if e.code() == HRESULT::from_win32(1223) => return Ok(None),
        Err(e) => return Err(format!("Open dialog failed: {e}")),
    }

    let item = unsafe { dialog.GetResult() }.map_err(|e| format!("GetResult failed: {e}"))?;
    let pwstr = unsafe { item.GetDisplayName(SIGDN_FILESYSPATH) }
        .map_err(|e| format!("GetDisplayName failed: {e}"))?;
    let path = unsafe {
        let mut len = 0usize;
        while *pwstr.0.add(len) != 0 {
            len += 1;
        }
        let s = String::from_utf16_lossy(std::slice::from_raw_parts(pwstr.0, len));
        CoTaskMemFree(Some(pwstr.0 as *const _));
        PathBuf::from(s)
    };
    Ok(Some(path))
}

pub fn prompt_save_file_dialog(owner: HWND, default_name: &str) -> Result<Option<PathBuf>, String> {
    let _com = StaComGuard::init()?;
    let dialog: IFileSaveDialog =
        unsafe { CoCreateInstance(&FileSaveDialog, None, CLSCTX_INPROC_SERVER) }
            .map_err(|e| format!("CoCreateInstance(FileSaveDialog) failed: {e}"))?;

    let filters = [
        COMDLG_FILTERSPEC {
            pszName: w!("Text Documents (*.txt)"),
            pszSpec: w!("*.txt"),
        },
        COMDLG_FILTERSPEC {
            pszName: w!("All Files (*.*)"),
            pszSpec: w!("*.*"),
        },
    ];
    unsafe {
        let _ = dialog.SetFileTypes(&filters);
        let _ = dialog.SetDefaultExtension(w!("txt"));
        let name_w = to_wide_null(OsStr::new(default_name));
        let _ = dialog.SetFileName(PCWSTR(name_w.as_ptr()));
        let _ = dialog.SetOptions(FOS_OVERWRITEPROMPT | FOS_PATHMUSTEXIST);
    }

    match unsafe { dialog.Show(Some(owner)) } {
        Ok(()) => {}
        Err(e) if e.code() == HRESULT::from_win32(1223) => return Ok(None),
        Err(e) => return Err(format!("Save dialog failed: {e}")),
    }

    let item = unsafe { dialog.GetResult() }.map_err(|e| format!("GetResult failed: {e}"))?;
    let pwstr = unsafe { item.GetDisplayName(SIGDN_FILESYSPATH) }
        .map_err(|e| format!("GetDisplayName failed: {e}"))?;
    let path = unsafe {
        let mut len = 0usize;
        while *pwstr.0.add(len) != 0 {
            len += 1;
        }
        let s = String::from_utf16_lossy(std::slice::from_raw_parts(pwstr.0, len));
        CoTaskMemFree(Some(pwstr.0 as *const _));
        PathBuf::from(s)
    };
    Ok(Some(path))
}
