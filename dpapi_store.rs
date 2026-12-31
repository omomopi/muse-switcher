//! 自建版第二級加強（第三級修復版）：DPAPI 加密整個 store 檔案、橋接執行嘗試紀錄、資料目錄 ACL。
//! 放入 windows/src-tauri/src/dpapi_store.rs，並在 lib.rs 加 `mod dpapi_store;`。
//!
//! 第三級修復（2026-12-31，配合 apply-tier3-patches.ps1）：
//! - `encode_store` 改回 `Option<String>`：Windows 上 DPAPI 加密失敗回 `None`，
//!   呼叫端（tier3 patch 後的 save_store_atomic）中止存檔，絕不退回明文。
//! - 非 Windows 平台仍回明文 `Some(json)`，僅供開發編譯；正式版只建 Windows，
//!   不得把非 Windows 建置當正式版散布（見 README-tier3修復說明.md）。
//! - 橋接紀錄寫入前清洗控制字元（防 log 注入偽造條目）；shell 命令摘要由
//!   tier3 patch 改為只記程式名＋長度，本模組再做一層清洗。
//! - ACL 收緊保留 SYSTEM 與 Administrators、處理 USERDOMAIN\USERNAME、
//!   失敗留下 eprintln 與 acl-tighten-failed.log，不再靜默。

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
/// 第三級修復：加密失敗回 `None`，呼叫端必須中止存檔，絕不寫明文。
/// 非 Windows 開發建置回明文 `Some(json)`（正式版只建 Windows，見檔頭說明）。
pub fn encode_store(json: &str) -> Option<String> {
  #[cfg(windows)]
  use base64::Engine as _;
  let result: Option<String>;
  #[cfg(windows)]
  {
    let cipher = protect_bytes(json.as_bytes())?;
    result = Some(format!(
      "{MARKER}{}",
      base64::engine::general_purpose::STANDARD.encode(cipher)
    ));
  }
  #[cfg(not(windows))]
  {
    eprintln!("[selfbuild] 非 Windows 建置：store 以明文存檔（僅供開發，勿當正式版）");
    result = Some(json.to_string());
  }
  result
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

/// 本機橋接執行嘗試紀錄：只記時間、工具與截斷後參數摘要，不記檔案內容。
/// 注意：紀錄寫在工具執行「之前」，代表嘗試而非批准/執行結果。
/// 第三級修復：寫入前把控制字元（含 \r \n \t）換成空白，防止偽造 log 條目。
pub fn append_approval_log(dir: &Path, tool: &str, args_summary: &str) {
  let _ = fs::create_dir_all(dir);
  let path = dir.join("local-bridge-approvals.log");
  let ts = std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|d| d.as_secs())
    .unwrap_or(0);
  let clean = |s: &str| -> String {
    s.chars()
      .map(|c| if c.is_control() { ' ' } else { c })
      .collect()
  };
  let summary: String = clean(args_summary).chars().take(300).collect();
  let tool = clean(tool);
  if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(path) {
    let _ = writeln!(f, "{ts}\t{tool}\t{summary}");
  }
}

/// 資料目錄 ACL 收緊：只允許目前 Windows 使用者、SYSTEM 與 Administrators 存取
/// （繼承權限移除）。第三級修復：保留 SYSTEM/Administrators（備份、防毒、系統服務
/// 不被鎖死）、網域帳號用 USERDOMAIN\USERNAME、失敗留下紀錄不靜默。
#[cfg(windows)]
pub fn tighten_dir_acl(dir: &Path) {
  use std::os::windows::process::CommandExt;
  const CREATE_NO_WINDOW: u32 = 0x0800_0000;
  let Ok(user) = std::env::var("USERNAME") else {
    record_acl_failure(dir, "USERNAME 環境變數不存在");
    return;
  };
  let user = user.trim();
  if user.is_empty() {
    record_acl_failure(dir, "USERNAME 為空");
    return;
  }
  // 網域帳號須帶網域前綴，否則 icacls 可能對到本機同名帳號或解析失敗；
  // USERDOMAIN 為 "." 或與電腦名相同時視為本機帳號，不加前綴。
  let principal = match std::env::var("USERDOMAIN") {
    Ok(domain) => {
      let domain = domain.trim();
      let computer = std::env::var("COMPUTERNAME").unwrap_or_default();
      if domain.is_empty() || domain == "." || domain.eq_ignore_ascii_case(computer.trim()) {
        user.to_string()
      } else {
        format!("{domain}\\{user}")
      }
    }
    Err(_) => user.to_string(),
  };
  let grants = [
    format!("{principal}:(OI)(CI)F"),
    "SYSTEM:(OI)(CI)F".to_string(),
    "BUILTIN\\Administrators:(OI)(CI)F".to_string(),
  ];
  let mut cmd = std::process::Command::new("icacls");
  cmd.arg(dir).args(["/inheritance:r"]);
  for grant in &grants {
    cmd.args(["/grant:r", grant]);
  }
  match cmd.creation_flags(CREATE_NO_WINDOW).output() {
    Ok(out) if out.status.success() => {}
    Ok(out) => {
      let msg = format!(
        "icacls 失敗 status={} stderr={}",
        out.status,
        String::from_utf8_lossy(&out.stderr).trim()
      );
      record_acl_failure(dir, &msg);
    }
    Err(e) => record_acl_failure(dir, &format!("icacls 無法執行：{e}")),
  }
}

#[cfg(windows)]
fn record_acl_failure(dir: &Path, msg: &str) {
  eprintln!("[selfbuild] 資料目錄 ACL 收緊失敗（{}）：{msg}", dir.display());
  let ts = std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|d| d.as_secs())
    .unwrap_or(0);
  let path = dir.join("acl-tighten-failed.log");
  if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(path) {
    let _ = writeln!(f, "{ts}\t{msg}");
  }
}

#[cfg(not(windows))]
pub fn tighten_dir_acl(_dir: &Path) {}
