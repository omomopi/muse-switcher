# Muse Switcher 第二級加強 patch（釘版 v1.9.5 / commit a6b1ff9，須先套第一級）
# 在 Fork 的 repo 根目錄執行，且 dpapi_store.rs 須與本腳本放在同一目錄（repo 根目錄）。
# 每處替換都驗證恰好命中一次，命中數不對就中止，不會默默套錯。
$ErrorActionPreference = "Stop"

function Replace-Once($path, $old, $new, $label) {
  # 正規化換行：Windows runner checkout 可能把源碼轉成 CRLF，與腳本內 LF 多行錨點失配
  $text = ([System.IO.File]::ReadAllText((Resolve-Path $path).Path, [System.Text.Encoding]::UTF8)) -replace "`r`n", "`n" -replace "`r", "`n"
  $old = $old -replace "`r`n", "`n" -replace "`r", "`n"
  $new = $new -replace "`r`n", "`n" -replace "`r", "`n"
  $count = ([regex]::Matches($text, [regex]::Escape($old))).Count
  if ($count -ne 1) { throw "[$label] 在 $path 命中 $count 次（應為 1），上游可能已改版，停止套用" }
  [System.IO.File]::WriteAllText((Resolve-Path $path).Path, $text.Replace($old, $new), (New-Object System.Text.UTF8Encoding $false))
  Write-Host "OK $label"
}

$lib     = "windows/src-tauri/src/lib.rs"
$models  = "windows/src-tauri/src/models.rs"
$manager = "windows/src-tauri/src/manager.rs"
$mainTs  = "src/renderer/main.ts"

# 1. 新增 DPAPI 模組
if (-not (Test-Path "dpapi_store.rs")) { throw "找不到 dpapi_store.rs，請與本腳本一起放在 repo 根目錄" }
Copy-Item "dpapi_store.rs" "windows/src-tauri/src/dpapi_store.rs" -Force
Replace-Once $lib "mod crypto_backup;" "mod crypto_backup;`nmod dpapi_store;" "註冊 dpapi_store 模組"

# 2. store 整檔 DPAPI 加密：讀取時解密（舊明文自動遷移，解密失敗先備份原檔）
$loadOld = @'
  let Ok(raw) = fs::read_to_string(path) else {
    return create_default_store();
  };
  let Ok(mut parsed) = serde_json::from_str::<MuseStoreFile>(&raw) else {
'@
$loadNew = @'
  let Ok(raw_file) = fs::read_to_string(path) else {
    return create_default_store();
  };
  let Some(raw) = crate::dpapi_store::decode_store(&raw_file) else {
    // DPAPI 解密失敗（例如換了 Windows 使用者）：保留原檔備份，避免被預設值覆寫
    let backup = path.with_extension(format!("dpapi-backup.{}", now_ms()));
    let _ = fs::copy(path, backup);
    return create_default_store();
  };
  let Ok(mut parsed) = serde_json::from_str::<MuseStoreFile>(&raw) else {
'@
Replace-Once $models $loadOld $loadNew "store 讀取解密"

$saveOld = @'
  let Ok(json) = serde_json::to_string_pretty(store) else {
    return;
  };
'@
$saveNew = @'
  let Ok(json) = serde_json::to_string_pretty(store) else {
    return;
  };
  let json = crate::dpapi_store::encode_store(&json);
'@
Replace-Once $models $saveOld $saveNew "store 存檔加密"

# 3. 資料目錄 ACL 收緊（啟動時）
$aclOld = @'
    let skills_dir = base.join("skills");
    let _ = fs::create_dir_all(&skills_dir);
'@
$aclNew = @'
    let skills_dir = base.join("skills");
    let _ = fs::create_dir_all(&skills_dir);
    crate::dpapi_store::tighten_dir_acl(&base);
'@
Replace-Once $manager $aclOld $aclNew "資料目錄 ACL"

# 4. 本機橋接執行紀錄（只記工具與參數摘要，不記檔案內容）
$logOld = @'
      "executeLocalBridgeTool" => {
        let tool = arg0.as_str().unwrap_or("").trim().to_string();
        let cfg = { self.inner.lock().await.store.settings.local_bridge.clone() };
        Ok(crate::local_bridge::execute_local_tool(&tool, &arg1, &cfg).await)
      }
'@
$logNew = @'
      "executeLocalBridgeTool" => {
        let tool = arg0.as_str().unwrap_or("").trim().to_string();
        let (cfg, log_dir) = {
          let st = self.inner.lock().await;
          (
            st.store.settings.local_bridge.clone(),
            st.store_path.parent().map(|p| p.to_path_buf()),
          )
        };
        if let Some(dir) = log_dir {
          let summary = match tool.as_str() {
            "shell_run" => arg1
              .get("command")
              .and_then(|v| v.as_str())
              .unwrap_or("")
              .to_string(),
            "fs_write_file" => format!(
              "path={}",
              arg1.get("path").and_then(|v| v.as_str()).unwrap_or("")
            ),
            _ => arg1
              .get("path")
              .and_then(|v| v.as_str())
              .unwrap_or("")
              .to_string(),
          };
          crate::dpapi_store::append_approval_log(&dir, &tool, &summary);
        }
        Ok(crate::local_bridge::execute_local_tool(&tool, &arg1, &cfg).await)
      }
'@
Replace-Once $manager $logOld $logNew "橋接批准紀錄"

# 5. Cookie 明文複製停用（改用加密備份 .musebackup）
$cookieOld = @'
      "copyAccountCookies" => {
        let id = arg0.as_str().ok_or("缺少账号 ID")?;
'@
$cookieNew = @'
      "copyAccountCookies" => {
        // 自建版第二級加強：停用 Cookie 明文複製，改用加密備份
        return Ok(json!({ "count": 0, "format": "disabled", "error": "自建版已停用 Cookie 明文複製，請改用加密備份" }));
        #[allow(unreachable_code)]
        let id = arg0.as_str().ok_or("缺少账号 ID")?;
'@
Replace-Once $manager $cookieOld $cookieNew "停用 Cookie 明文複製"

# 6. shell 危險命令紅字警告（批准視窗）
$riskOld = '    const isDangerTool = lm.call.tool === "shell_run" || lm.call.tool === "fs_write_file";'
$riskNew = @'
    const isDangerTool = lm.call.tool === "shell_run" || lm.call.tool === "fs_write_file";
    const shellCmd = lm.call.tool === "shell_run" ? String((lm.call.args as any)?.command || "") : "";
    const shellRisk = /\b(del|erase|rmdir|rd|format|shutdown|restart|reg\s+(add|delete)|net\s+user|powershell|pwsh|curl|wget|invoke-webrequest|iwr|certutil|bitsadmin|mshta|rundll32|takeown|icacls|diskpart|bcdedit|vssadmin)\b/i.test(shellCmd);
'@
Replace-Once $mainTs $riskOld $riskNew "shell 風險偵測"

$warnOld = '            <pre class="mono" style="margin:0;padding:10px 12px;border-radius:8px;background:var(--panel-subtle);border:1px solid var(--border);max-height:260px;overflow:auto;font-size:12px;white-space:pre-wrap;word-break:break-all">${esc(argsPretty)}</pre>'
$warnNew = $warnOld + "`n" + '            ${shellRisk ? `<div style="padding:10px 12px;border-radius:8px;background:rgba(220,38,38,.12);border:1px solid rgba(220,38,38,.55);color:#dc2626;font-weight:600">${bi("⚠ 高風險命令：含刪除／下載／系統變更關鍵字，批准前請逐字核對", "High-risk command: contains delete/download/system-change keywords — verify word by word")}</div>` : ""}'
Replace-Once $mainTs $warnOld $warnNew "shell 風險警告顯示"

Write-Host "第二級 patch 全部套用完成。"
