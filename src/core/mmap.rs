use std::path::Path;

use windows::core::PCWSTR;
use windows::Win32::Foundation::{CloseHandle, HANDLE, INVALID_HANDLE_VALUE};
use windows::Win32::Storage::FileSystem::{
    CreateFileW, GetFileSizeEx, FILE_ATTRIBUTE_NORMAL, FILE_GENERIC_READ, FILE_SHARE_DELETE,
    FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
};
use windows::Win32::System::Memory::{
    CreateFileMappingW, MapViewOfFile, UnmapViewOfFile, FILE_MAP_READ, MEMORY_MAPPED_VIEW_ADDRESS,
    PAGE_READONLY,
};

use crate::platform::to_wide_null;

/// Read-only Win32 memory-mapped file (`CreateFileMappingW` + `MapViewOfFile`).
pub struct MappedFile {
    file_handle: HANDLE,
    mapping_handle: HANDLE,
    view: MEMORY_MAPPED_VIEW_ADDRESS,
    len: usize,
}

unsafe impl Send for MappedFile {}
unsafe impl Sync for MappedFile {}

impl MappedFile {
    pub fn open(path: &Path) -> Result<Option<Self>, String> {
        let wide = to_wide_null(path.as_os_str());
        let file_handle = unsafe {
            CreateFileW(
                PCWSTR(wide.as_ptr()),
                FILE_GENERIC_READ.0,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                None,
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL,
                None,
            )
        }
        .map_err(|e| format!("CreateFileW({}) failed: {e}", path.display()))?;

        if file_handle == INVALID_HANDLE_VALUE {
            return Err(format!("CreateFileW({}) returned INVALID_HANDLE_VALUE", path.display()));
        }

        let mut size_i64: i64 = 0;
        if unsafe { GetFileSizeEx(file_handle, &mut size_i64) }.is_err() {
            unsafe {
                let _ = CloseHandle(file_handle);
            }
            return Err(format!("GetFileSizeEx({}) failed", path.display()));
        }

        if size_i64 <= 0 {
            unsafe {
                let _ = CloseHandle(file_handle);
            }
            return Ok(None);
        }

        let len = usize::try_from(size_i64)
            .map_err(|_| "File is too large for process address space".to_string())?;

        let mapping_handle = unsafe {
            CreateFileMappingW(file_handle, None, PAGE_READONLY, 0, 0, PCWSTR::null())
        }
        .map_err(|e| {
            unsafe {
                let _ = CloseHandle(file_handle);
            }
            format!("CreateFileMappingW failed: {e}")
        })?;

        let view = unsafe { MapViewOfFile(mapping_handle, FILE_MAP_READ, 0, 0, 0) };
        if view.Value.is_null() {
            unsafe {
                let _ = CloseHandle(mapping_handle);
                let _ = CloseHandle(file_handle);
            }
            return Err("MapViewOfFile returned null".to_string());
        }

        Ok(Some(Self {
            file_handle,
            mapping_handle,
            view,
            len,
        }))
    }

    #[inline]
    pub fn as_bytes(&self) -> &[u8] {
        unsafe { std::slice::from_raw_parts(self.view.Value.cast::<u8>(), self.len) }
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.len
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }
}

impl Drop for MappedFile {
    fn drop(&mut self) {
        unsafe {
            if !self.view.Value.is_null() {
                let _ = UnmapViewOfFile(self.view);
            }
            if !self.mapping_handle.is_invalid() && self.mapping_handle != INVALID_HANDLE_VALUE {
                let _ = CloseHandle(self.mapping_handle);
            }
            if !self.file_handle.is_invalid() && self.file_handle != INVALID_HANDLE_VALUE {
                let _ = CloseHandle(self.file_handle);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mmap_reads_temp_file() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("sample.txt");
        std::fs::write(&path, b"hello memory map\nline 2").expect("write");
        let mapped = MappedFile::open(&path).expect("open").expect("non-empty");
        assert_eq!(mapped.as_bytes(), b"hello memory map\nline 2");
    }
}
