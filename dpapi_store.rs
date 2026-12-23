//! 自建版第二級加強：DPAPI 加密整個 store 檔案、批准紀錄、資料目錄 ACL。
//! 放入 windows/src-tauri/src/dpapi_store.rs，並在 lib.rs 加 `mod dpapi_store;`。
//! 非 Windows 平台自動退回明文（僅供開發編譯，正式版只建 Windows）。

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;

const MARKER: &str = "MUSE-SWITCHER-DPAPI-V1\n";

#[cfg(windows)]
mod ffi {
  use std::ffi::c_void;

  #[repr(C)]
  pub struct DataBlob {
    pub cb_data: u32,
    pub pb_data: *mut u8,
  }

  #[link(name = "crypt32")]
  extern "system" {
    pub fn CryptProtectData(
      p_data_in: *const DataBlob,
      sz_data_descr: *const u16,
      p_optional_entropy: *const DataBlob,
      pv_reserved: *mut c_void,
      p_prompt_struct: *mut c_void,
      dw_flags: u32,
      p_data_out: *mut DataBlob,
    ) -> i32;
    pub fn CryptUnprotectData(
      p_data_in: *const DataBlob,
      ppsz_data_descr: *mut *mut u16,
      p_optional_entropy: *const DataBlob,
      pv_reserved: *mut c_void,
      p_prompt_struct: *mut c_void,
      dw_flags: u32,
      p_data_out: *mut DataBlob,
    ) -> i32;
  }

  #[link(name = "kernel32")]
  extern "system" {
    pub fn LocalFree(h_mem: *mut c_void) -> *mut c_void;
  }
}

#[cfg(windows)]
fn protect_bytes(plain: &[u8]) -> Option<Vec<u8>> {
  use ffi::*;
  let input = DataBlob {
    cb_data: plain.len() as u32,
    pb_data: plain.as_ptr() as *mut u8,
  };
  let mut output = DataBlob {
    cb_data: 0,
    pb_data: std::ptr::null_mut(),
  };
  // CRYPTPROTECT_UI_FORBIDDEN = 0x1，避免跳出系統提示視窗
  let ok = unsafe {
    CryptProtectData(
      &input,
      std::ptr::null(),
      std::ptr::null(),
      std::ptr::null_mut(),
      std::ptr::null_mut(),
      0x1,
      &mut output,
    )
  };
  if ok == 0 || output.pb_data.is_null() {
    return None;
  }
  let bytes = unsafe { std::slice::from_raw_parts(output.pb_data, output.cb_data as usize) }.to_vec();
  unsafe { LocalFree(output.pb_data as *mut std::ffi::c_void) };
  Some(bytes)
}

#[cfg(windows)]
fn unprotect_bytes(cipher: &[u8]) -> Option<Vec<u8>> {
  use ffi::*;
  let input = DataBlob {
    cb_data: cipher.len() as u32,
    pb_data: cipher.as_ptr() as *mut u8,
  };
  let mut output = DataBlob {
    cb_data: 0,
    pb_data: std::ptr::null_mut(),
  };
  let ok = unsafe {
    CryptUnprotectData(
      &input,
      std::ptr::null_mut(),
      std::ptr::null(),
      std::ptr::null_mut(),
      std::ptr::null_mut(),
      0x1,
      &mut output,
    )
  };
  if ok == 0 || output.pb_data.is_null() {
    return None;
  }
  let bytes = unsafe { std::slice::from_raw_parts(output.pb_data, output.cb_data as usize) }.to_vec();
  unsafe { LocalFree(output.pb_data as *mut std::ffi::c_void) };
  Some(bytes)
}

#[cfg(not(windows))]
fn protect_bytes(_plain: &[u8]) -> Option<Vec<u8>> {
  None
}

#[cfg(not(windows))]
fn unprotect_bytes(_cipher: &[u8]) -> Option<Vec<u8>> {
  None
}

/// 存檔前編碼：Windows 上以 DPAPI（CurrentUser）加密整個 store JSON。
/// 加密失敗時退回明文，避免資料遺失；下次存檔會再嘗試加密。
pub fn encode_store(json: &str) -> String {
  use base64::Engine;
  match protect_bytes(json.as_bytes()) {
    Some(cipher) => format!(
      "{MARKER}{}",
      base64::engine::general_purpose::STANDARD.encode(cipher)
    ),
    None => json.to_string(),
  }
}

/// 讀檔時解碼：有標記就解密；無標記視為舊版明文（遷移，下次存檔自動加密）。
/// 解密失敗回 None，呼叫端應視為損壞並保留原檔，不要覆寫。
pub fn decode_store(raw: &str) -> Option<String> {
  use base64::Engine;
  let Some(rest) = raw.strip_prefix(MARKER) else {
    return Some(raw.to_string());
  };
  let cipher = base64::engine::general_purpose::STANDARD
    .decode(rest.trim())
    .ok()?;
  let plain = unprotect_bytes(&cipher)?;
  String::from_utf8(plain).ok()
}

/// 本機橋接執行紀錄：只記時間、工具與截斷後參數摘要，不記檔案內容。
pub fn append_approval_log(dir: &Path, tool: &str, args_summary: &str) {
  let _ = fs::create_dir_all(dir);
  let path = dir.join("local-bridge-approvals.log");
  let ts = std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|d| d.as_secs())
    .unwrap_or(0);
  let summary: String = args_summary.chars().take(300).collect();
  if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(path) {
    let _ = writeln!(f, "{ts}\t{tool}\t{summary}");
  }
}

/// 資料目錄 ACL 收緊：只允許目前 Windows 使用者存取（繼承權限移除）。
#[cfg(windows)]
pub fn tighten_dir_acl(dir: &Path) {
  use std::os::windows::process::CommandExt;
  const CREATE_NO_WINDOW: u32 = 0x0800_0000;
  let Ok(user) = std::env::var("USERNAME") else {
    return;
  };
  if user.trim().is_empty() {
    return;
  }
  let grant = format!("{}:(OI)(CI)F", user.trim());
  let _ = std::process::Command::new("icacls")
    .arg(dir)
    .args(["/inheritance:r", "/grant:r", &grant])
    .creation_flags(CREATE_NO_WINDOW)
    .output();
}

#[cfg(not(windows))]
pub fn tighten_dir_acl(_dir: &Path) {}
