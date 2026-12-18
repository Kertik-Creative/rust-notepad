#![windows_subsystem = "windows"]

use std::ffi::OsStr;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use windows::core::{Interface, PCWSTR, PWSTR};
use windows::Win32::Foundation::ERROR_FILE_NOT_FOUND;
use windows::Win32::System::Com::{
    CoCreateInstance, CoTaskMemFree, IPersistFile, CLSCTX_INPROC_SERVER,
};
use windows::Win32::System::Registry::{
    RegCloseKey, RegCreateKeyExW, RegDeleteTreeW, RegSetValueExW, HKEY, HKEY_CURRENT_USER,
    KEY_WRITE, REG_DWORD, REG_OPTION_NON_VOLATILE, REG_SZ,
};
use windows::Win32::UI::Shell::{
    FOLDERID_Desktop, FOLDERID_LocalAppData, FOLDERID_Programs, IShellLinkW, SHChangeNotify,
    SHGetKnownFolderPath, ShellLink, KF_FLAG_DEFAULT, SHCNE_ASSOCCHANGED, SHCNF_IDLIST,
};
use windows::Win32::UI::WindowsAndMessaging::{
    MessageBoxW, IDOK, IDYES, MB_ICONERROR, MB_ICONINFORMATION, MB_ICONWARNING, MB_OK,
    MB_OKCANCEL, MB_YESNO,
};

use rust_notepad::platform::StaComGuard;

const APP_NAME: &str = "Rust Notepad";
const APP_VERSION: &str = env!("CARGO_PKG_VERSION");
const PUBLISHER: &str = "Kertik-Creative";
const REPO_URL: &str = "https://github.com/Kertik-Creative/rust-notepad";
const UNINSTALL_SUBKEY: &str =
    "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\RustNotepad";
const APP_PATHS_SUBKEY: &str =
    "Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\rust-notepad.exe";
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

const PAYLOAD_EXE: &[u8] =
    include_bytes!(concat!(env!("CARGO_MANIFEST_DIR"), "/target/release/rust-notepad.exe"));

#[derive(Debug, Clone, PartialEq, Eq)]
struct SetupOptions {
    uninstall: bool,
    silent: bool,
    no_desktop: bool,
    launch: bool,
}

impl SetupOptions {
    fn from_args<I, S>(args: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<str>,
    {
        let mut opts = Self {
            uninstall: false,
            silent: false,
            no_desktop: false,
            launch: false,
        };
        for arg in args.into_iter().skip(1) {
            match arg.as_ref().to_ascii_lowercase().as_str() {
                "--uninstall" | "/uninstall" => opts.uninstall = true,
                "--silent" | "/s" | "-s" => opts.silent = true,
                "--no-desktop" => opts.no_desktop = true,
                "--launch" => opts.launch = true,
                _ => {}
            }
        }
        opts
    }
}

#[derive(Debug, Clone)]
struct InstallPaths {
    install_dir: PathBuf,
    exe_path: PathBuf,
    uninstaller_path: PathBuf,
    start_menu_lnk: PathBuf,
    desktop_lnk: PathBuf,
}

impl InstallPaths {
    fn from_roots(local_app_data: &Path, start_menu_programs: &Path, desktop: &Path) -> Self {
        let install_dir = local_app_data.join("Programs").join(APP_NAME);
        Self {
            exe_path: install_dir.join("rust-notepad.exe"),
            uninstaller_path: install_dir.join("uninstall.exe"),
            start_menu_lnk: start_menu_programs.join(format!("{APP_NAME}.lnk")),
            desktop_lnk: desktop.join(format!("{APP_NAME}.lnk")),
            install_dir,
        }
    }

    fn resolve() -> Result<Self, String> {
        let local_app_data = known_folder_path(&FOLDERID_LocalAppData)?;
        let start_menu_programs = known_folder_path(&FOLDERID_Programs)?;
        let desktop = known_folder_path(&FOLDERID_Desktop)?;
        Ok(Self::from_roots(&local_app_data, &start_menu_programs, &desktop))
    }
}

fn to_wide_null(s: &OsStr) -> Vec<u16> {
    s.encode_wide().chain(std::iter::once(0)).collect()
}

fn known_folder_path(folder_id: &windows::core::GUID) -> Result<PathBuf, String> {
    let raw: PWSTR = unsafe { SHGetKnownFolderPath(folder_id, KF_FLAG_DEFAULT, None) }
        .map_err(|e| format!("SHGetKnownFolderPath failed: {e}"))?;
    let path = unsafe {
        let mut len = 0usize;
        while *raw.0.add(len) != 0 {
            len += 1;
        }
        let slice = std::slice::from_raw_parts(raw.0, len);
        let os = std::ffi::OsString::from_wide(slice);
        CoTaskMemFree(Some(raw.0 as *const std::ffi::c_void));
        PathBuf::from(os)
    };
    Ok(path)
}

fn show_msg(
    text: &str,
    title: &str,
    flags: windows::Win32::UI::WindowsAndMessaging::MESSAGEBOX_STYLE,
) -> windows::Win32::UI::WindowsAndMessaging::MESSAGEBOX_RESULT {
    let text_w = to_wide_null(OsStr::new(text));
    let title_w = to_wide_null(OsStr::new(title));
    unsafe { MessageBoxW(None, PCWSTR(text_w.as_ptr()), PCWSTR(title_w.as_ptr()), flags) }
}

fn create_shortcut(
    lnk_path: &Path,
    target_exe: &Path,
    working_dir: &Path,
    description: &str,
) -> Result<(), String> {
    if let Some(parent) = lnk_path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("Failed to create shortcut dir {}: {e}", parent.display()))?;
    }
    let link: IShellLinkW = unsafe { CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER) }
        .map_err(|e| format!("CoCreateInstance(ShellLink) failed: {e}"))?;

    let target_w = to_wide_null(target_exe.as_os_str());
    let dir_w = to_wide_null(working_dir.as_os_str());
    let desc_w = to_wide_null(OsStr::new(description));

    unsafe {
        link.SetPath(PCWSTR(target_w.as_ptr()))
            .map_err(|e| format!("IShellLinkW::SetPath failed: {e}"))?;
        link.SetWorkingDirectory(PCWSTR(dir_w.as_ptr()))
            .map_err(|e| format!("IShellLinkW::SetWorkingDirectory failed: {e}"))?;
        link.SetDescription(PCWSTR(desc_w.as_ptr()))
            .map_err(|e| format!("IShellLinkW::SetDescription failed: {e}"))?;
        link.SetIconLocation(PCWSTR(target_w.as_ptr()), 0)
            .map_err(|e| format!("IShellLinkW::SetIconLocation failed: {e}"))?;
    }

    let persist: IPersistFile = link
        .cast()
        .map_err(|e| format!("QueryInterface(IPersistFile) failed: {e}"))?;
    let lnk_w = to_wide_null(lnk_path.as_os_str());
    unsafe { persist.Save(PCWSTR(lnk_w.as_ptr()), true) }
        .map_err(|e| format!("IPersistFile::Save({}) failed: {e}", lnk_path.display()))?;
    Ok(())
}

fn reg_create_key(subkey: &str) -> Result<HKEY, String> {
    let subkey_w = to_wide_null(OsStr::new(subkey));
    let mut hkey = HKEY::default();
    let status = unsafe {
        RegCreateKeyExW(
            HKEY_CURRENT_USER,
            PCWSTR(subkey_w.as_ptr()),
            Some(0),
            None,
            REG_OPTION_NON_VOLATILE,
            KEY_WRITE,
            None,
            &mut hkey,
            None,
        )
    };
    if status.is_ok() {
        Ok(hkey)
    } else {
        Err(format!("RegCreateKeyExW({subkey}) failed: {status:?}"))
    }
}

fn reg_set_sz(hkey: HKEY, name: Option<&str>, value: &str) -> Result<(), String> {
    let name_w = name.map(|n| to_wide_null(OsStr::new(n)));
    let val_w = to_wide_null(OsStr::new(value));
    let bytes = unsafe { std::slice::from_raw_parts(val_w.as_ptr().cast::<u8>(), val_w.len() * 2) };
    let status = unsafe {
        RegSetValueExW(
            hkey,
            name_w.as_ref().map_or(PCWSTR::null(), |v| PCWSTR(v.as_ptr())),
            Some(0),
            REG_SZ,
            Some(bytes),
        )
    };
    if status.is_ok() {
        Ok(())
    } else {
        Err(format!("RegSetValueExW failed: {status:?}"))
    }
}

fn reg_set_dword(hkey: HKEY, name: &str, value: u32) -> Result<(), String> {
    let name_w = to_wide_null(OsStr::new(name));
    let bytes = value.to_le_bytes();
    let status = unsafe {
        RegSetValueExW(
            hkey,
            PCWSTR(name_w.as_ptr()),
            Some(0),
            REG_DWORD,
            Some(&bytes),
        )
    };
    if status.is_ok() {
        Ok(())
    } else {
        Err(format!("RegSetValueExW({name}) failed: {status:?}"))
    }
}

fn reg_delete_tree(subkey: &str) -> Result<(), String> {
    let subkey_w = to_wide_null(OsStr::new(subkey));
    let status = unsafe { RegDeleteTreeW(HKEY_CURRENT_USER, PCWSTR(subkey_w.as_ptr())) };
    if status.is_ok() || status == ERROR_FILE_NOT_FOUND {
        Ok(())
    } else {
        Err(format!("RegDeleteTreeW({subkey}) failed: {status:?}"))
    }
}

fn write_uninstall_registry(paths: &InstallPaths) -> Result<(), String> {
    let hkey = reg_create_key(UNINSTALL_SUBKEY)?;
    let uninstall_cmd = format!("\"{}\" --uninstall", paths.uninstaller_path.display());
    let estimated_kb = (PAYLOAD_EXE.len() as u64).div_ceil(1024) as u32;
    let res: Result<(), String> = (|| {
        reg_set_sz(hkey, Some("DisplayName"), APP_NAME)?;
        reg_set_sz(hkey, Some("DisplayVersion"), APP_VERSION)?;
        reg_set_sz(hkey, Some("Publisher"), PUBLISHER)?;
        reg_set_sz(hkey, Some("URLInfoAbout"), REPO_URL)?;
        reg_set_sz(hkey, Some("DisplayIcon"), &paths.exe_path.display().to_string())?;
        reg_set_sz(hkey, Some("InstallLocation"), &paths.install_dir.display().to_string())?;
        reg_set_sz(hkey, Some("UninstallString"), &uninstall_cmd)?;
        reg_set_sz(hkey, Some("QuietUninstallString"), &format!("{uninstall_cmd} --silent"))?;
        reg_set_dword(hkey, "EstimatedSize", estimated_kb)?;
        reg_set_dword(hkey, "NoModify", 1)?;
        reg_set_dword(hkey, "NoRepair", 1)?;
        Ok(())
    })();
    unsafe {
        let _ = RegCloseKey(hkey);
    }
    res?;

    let app_key = reg_create_key(APP_PATHS_SUBKEY)?;
    let app_res = (|| {
        reg_set_sz(app_key, None, &paths.exe_path.display().to_string())?;
        reg_set_sz(app_key, Some("Path"), &paths.install_dir.display().to_string())
    })();
    unsafe {
        let _ = RegCloseKey(app_key);
    }
    app_res
}

fn install(paths: &InstallPaths, opts: &SetupOptions) -> Result<(), String> {
    std::fs::create_dir_all(&paths.install_dir)
        .map_err(|e| format!("Failed to create {}: {e}", paths.install_dir.display()))?;
    std::fs::write(&paths.exe_path, PAYLOAD_EXE)
        .map_err(|e| format!("Failed to write {}: {e}", paths.exe_path.display()))?;
    if let Ok(self_exe) = std::env::current_exe() {
        let _ = std::fs::copy(&self_exe, &paths.uninstaller_path);
    }
    create_shortcut(
        &paths.start_menu_lnk,
        &paths.exe_path,
        &paths.install_dir,
        "Rust Notepad — Windows 11 Notepad Alternative",
    )?;
    if !opts.no_desktop {
        create_shortcut(
            &paths.desktop_lnk,
            &paths.exe_path,
            &paths.install_dir,
            "Rust Notepad — Windows 11 Notepad Alternative",
        )?;
    }
    write_uninstall_registry(paths)?;
    unsafe {
        SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, None, None);
    }
    Ok(())
}

fn uninstall(paths: &InstallPaths) -> Result<(), String> {
    let _ = std::fs::remove_file(&paths.start_menu_lnk);
    let _ = std::fs::remove_file(&paths.desktop_lnk);
    reg_delete_tree(UNINSTALL_SUBKEY)?;
    reg_delete_tree(APP_PATHS_SUBKEY)?;
    let _ = std::fs::remove_file(&paths.exe_path);
    let _ = std::fs::remove_file(&paths.uninstaller_path);
    let _ = std::fs::remove_dir(&paths.install_dir);
    let dir_str = paths.install_dir.display().to_string();
    let script = format!("ping 127.0.0.1 -n 2 > nul & rmdir /s /q \"{dir_str}\"");
    let _ = Command::new("cmd.exe")
        .args(["/C", &script])
        .creation_flags(CREATE_NO_WINDOW)
        .spawn();
    unsafe {
        SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, None, None);
    }
    Ok(())
}

fn main() {
    let opts = SetupOptions::from_args(std::env::args());
    let _com = match StaComGuard::init() {
        Ok(g) => g,
        Err(e) => {
            if !opts.silent {
                show_msg(&format!("COM initialization failed: {e}"), APP_NAME, MB_OK | MB_ICONERROR);
            }
            return;
        }
    };
    let paths = match InstallPaths::resolve() {
        Ok(p) => p,
        Err(e) => {
            if !opts.silent {
                show_msg(&format!("Failed to resolve install paths: {e}"), APP_NAME, MB_OK | MB_ICONERROR);
            }
            return;
        }
    };

    if opts.uninstall {
        if !opts.silent {
            let ans = show_msg(
                &format!("Uninstall {APP_NAME} from your user account?"),
                &format!("{APP_NAME} Uninstall"),
                MB_YESNO | MB_ICONWARNING,
            );
            if ans != IDYES {
                return;
            }
        }
        match uninstall(&paths) {
            Ok(()) => {
                if !opts.silent {
                    show_msg(&format!("{APP_NAME} has been uninstalled."), &format!("{APP_NAME} Uninstall"), MB_OK | MB_ICONINFORMATION);
                }
            }
            Err(e) => {
                if !opts.silent {
                    show_msg(&format!("Uninstall failed: {e}"), &format!("{APP_NAME} Uninstall"), MB_OK | MB_ICONERROR);
                }
            }
        }
        return;
    }

    if !opts.silent {
        let ans = show_msg(
            &format!(
                "Install {APP_NAME} v{APP_VERSION} to:\n{}\n\nThis will create Start Menu and Desktop shortcuts and register {APP_NAME} in Windows Installed Apps.",
                paths.install_dir.display()
            ),
            &format!("{APP_NAME} Setup"),
            MB_OKCANCEL | MB_ICONINFORMATION,
        );
        if ans != IDOK {
            return;
        }
    }

    match install(&paths, &opts) {
        Ok(()) => {
            if opts.launch {
                let _ = Command::new(&paths.exe_path).spawn();
            } else if !opts.silent {
                let ans = show_msg(
                    &format!("{APP_NAME} v{APP_VERSION} is installed!\n\nLaunch {APP_NAME} now?"),
                    &format!("{APP_NAME} Setup"),
                    MB_YESNO | MB_ICONINFORMATION,
                );
                if ans == IDYES {
                    let _ = Command::new(&paths.exe_path).spawn();
                }
            }
        }
        Err(e) => {
            if !opts.silent {
                show_msg(&format!("Installation failed:\n\n{e}"), &format!("{APP_NAME} Setup"), MB_OK | MB_ICONERROR);
            }
        }
    }
}
