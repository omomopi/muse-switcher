# Muse Switcher 第三級修復 patch（釘版 v1.9.5 / commit a6b1ff9，須先依序套第一、第二級）
# 修復 2026-12-31 Gemini 檢查＋人工核對的成立發現：
#   1. 執行期 handler 可重開 tier1 強制關閉的功能 -> 在 handler 與決策點硬鎖
#   2. plugin builtin-auto-approve 同步繞過（重開程式自動批准復活）-> 載入時一併關 plugin、決策點寫死 false
#   3. DPAPI 加密失敗靜默退回明文 -> encode_store 回 Option，失敗中止存檔（配合更新版 dpapi_store.rs）
#   4. 橋接 log 記完整 shell 命令 -> 只記程式名＋長度（log 清洗在更新版 dpapi_store.rs）
#   5. shell 危險命令黑名單擴充（仍只是警告、非攔截）
# 在 Fork 的 repo 根目錄（釘版樹）執行；每處替換都驗證恰好命中一次，命中數不對就中止。
$ErrorActionPreference = "Stop"

function Replace-Once($path, $old, $new, $label) {
  # 正規化換行：Windows runner checkout 可能把源碼轉成 CRLF，與腳本內 LF 多行錨點失配
  $text = ([System.IO.File]::ReadAllText((Resolve-Path $path).Path, [System.Text.Encoding]::UTF8)) -replace "`r`n", "`n" -replace "`r", "`n"
  $old = $old -replace "`r`n", "`n" -replace "`r", "`n"
  $new = $new -replace "`r`n", "`n" -replace "`r", "`n"
  $count = ([regex]::Matches($text, [regex]::Escape($old))).Count
  if ($count -ne 1) { throw "[$label] 在 $path 命中 $count 次（應為 1），上游或前級 patch 可能已改版，停止套用" }
  [System.IO.File]::WriteAllText((Resolve-Path $path).Path, $text.Replace($old, $new), (New-Object System.Text.UTF8Encoding $false))
  Write-Host "OK $label"
}

$models  = "windows/src-tauri/src/models.rs"
$manager = "windows/src-tauri/src/manager.rs"
$mainTs  = "src/renderer/main.ts"

# 1. 載入時一併關閉 auto-approve plugin（修 plugin 同步繞過：
#    load_store 先把 plugin enabled 同步成舊設定值，tier1 只關 settings 沒關 plugin）
$loadOld = @'
  // 自建版第一級加強：高危功能強制關閉
  parsed.settings.auto_approve = false;
  parsed.settings.auto_check_updates = false;
  parsed.settings.relay.enabled = false;
  parsed.settings.relay_vault.enabled = false;
  parsed.mcp_gateway_enabled = false;
  parsed.settings.relay_vault.normalize();
'@
$loadNew = @'
  // 自建版第一級加強：高危功能強制關閉
  parsed.settings.auto_approve = false;
  parsed.settings.auto_check_updates = false;
  parsed.settings.relay.enabled = false;
  parsed.settings.relay_vault.enabled = false;
  parsed.mcp_gateway_enabled = false;
  // 自建版第三級修復：plugin 同步發生在強制關閉之前，必須一併關閉，
  // 否則曾開過自動批准的舊設定檔重開程式後 plugin 仍為 true 而復活。
  for pl in parsed.plugins.iter_mut() {
    if pl.id == "builtin-auto-approve" {
      pl.enabled = false;
    }
  }
  parsed.settings.relay_vault.normalize();
'@
Replace-Once $models $loadOld $loadNew "載入時一併關閉 auto-approve plugin"

# 2. 決策點硬鎖：sync_plugins_to_account 不再看 settings/plugin 狀態
$autoOld = @'
      let auto_enabled =
        st.store.settings.auto_approve || auto_pl.map(|p| p.enabled).unwrap_or(false);
'@
$autoNew = @'
      // 自建版第三級修復：自動批准在決策點硬鎖為關閉，
      // 不受 settings.auto_approve 或 plugin enabled 任何殘留狀態影響。
      let auto_enabled = false;
'@
Replace-Once $manager $autoOld $autoNew "自動批准決策點硬鎖"

# 3. togglePlugin：builtin-auto-approve 不可開啟（其他 plugin 不受影響）
$toggleOld = @'
        let pid = arg0.as_str().ok_or("缺少 pluginId")?;
        let en = arg1.as_bool().unwrap_or(true);
'@
$toggleNew = @'
        let pid = arg0.as_str().ok_or("缺少 pluginId")?;
        let en = arg1.as_bool().unwrap_or(true);
        // 自建版第三級修復：自動批准 plugin 硬鎖，開啟請求一律改為關閉。
        let en = if pid == "builtin-auto-approve" { false } else { en };
'@
Replace-Once $manager $toggleOld $toggleNew "togglePlugin 鎖定 auto-approve"

# 4. updateSettings：autoApprove 不可開啟
$settingsAutoOld = @'
          if let Some(a) = arg0.get("autoApprove").and_then(|v| v.as_bool()) {
            st.store.settings.auto_approve = a;
            if let Some(p) = st.store.plugins.iter_mut().find(|p| p.id == "builtin-auto-approve") {
              p.enabled = a;
            }
          }
'@
$settingsAutoNew = @'
          if let Some(a) = arg0.get("autoApprove").and_then(|v| v.as_bool()) {
            // 自建版第三級修復：自動批准硬鎖，忽略開啟請求並提示。
            if a {
              st.notice = Some("自建版已鎖定自動批准，無法開啟".into());
            }
            st.store.settings.auto_approve = false;
            if let Some(p) = st.store.plugins.iter_mut().find(|p| p.id == "builtin-auto-approve") {
              p.enabled = false;
            }
          }
'@
Replace-Once $manager $settingsAutoOld $settingsAutoNew "updateSettings 鎖定 autoApprove"

# 5. updateSettings：autoCheckUpdates 不可開啟（手動 checkForUpdates 不受影響）
$settingsUpdOld = @'
          if let Some(acu) = arg0.get("autoCheckUpdates").and_then(|v| v.as_bool()) {
            st.store.settings.auto_check_updates = acu;
          }
'@
$settingsUpdNew = @'
          if let Some(acu) = arg0.get("autoCheckUpdates").and_then(|v| v.as_bool()) {
            // 自建版第三級修復：自動檢查更新硬鎖，忽略開啟請求並提示。
            if acu {
              st.notice = Some("自建版已鎖定自動檢查更新，無法開啟（手動檢查不受影響）".into());
            }
            st.store.settings.auto_check_updates = false;
          }
'@
Replace-Once $manager $settingsUpdOld $settingsUpdNew "updateSettings 鎖定 autoCheckUpdates"

# 6. updateRelayConfig：relay 不可開啟（其他 relay 設定照常保存）
$relayOld = @'
          if let Some(en) = arg0.get("enabled").and_then(|v| v.as_bool()) {
            st.store.settings.relay.enabled = en;
          }
'@
$relayNew = @'
          if let Some(en) = arg0.get("enabled").and_then(|v| v.as_bool()) {
            // 自建版第三級修復：手機互聯 Relay 硬鎖，忽略開啟請求。
            let _ = en;
            st.store.settings.relay.enabled = false;
          }
'@
Replace-Once $manager $relayOld $relayNew "updateRelayConfig 鎖定 relay"

# 7. saveRelayVaultConfig：relay_vault 不可啟用（設定本身照常保存）
$vaultOld = @'
          let enabled = cfg.enabled;
          st.store.settings.relay_vault = cfg;
'@
$vaultNew = @'
          // 自建版第三級修復：共享接力庫自動任務硬鎖，保存前強制關閉。
          cfg.enabled = false;
          let enabled = cfg.enabled;
          st.store.settings.relay_vault = cfg;
'@
Replace-Once $manager $vaultOld $vaultNew "saveRelayVaultConfig 鎖定 relay_vault"

# 8. updateMcpGatewayConfig：MCP gateway 不可開啟
$mcpOld = @'
          if let Some(en) = enabled_opt {
            st.store.mcp_gateway_enabled = en;
          }
'@
$mcpNew = @'
          if let Some(en) = enabled_opt {
            // 自建版第三級修復：MCP gateway 硬鎖，忽略開啟請求並提示。
            if en {
              st.notice = Some("自建版已鎖定 MCP gateway，無法開啟".into());
            }
            st.store.mcp_gateway_enabled = false;
          }
'@
Replace-Once $manager $mcpOld $mcpNew "updateMcpGatewayConfig 鎖定 MCP"

# 9. configure_mcp_gateway 決策點：不論 store 殘留狀態，一律以關閉設定 gateway
$mcpCfgOld = @'
      (
        st.store.mcp_gateway_enabled,
        st.store.mcp_gateway_port,
'@
$mcpCfgNew = @'
      (
        // 自建版第三級修復：MCP gateway 決策點硬鎖為關閉。
        false,
        st.store.mcp_gateway_port,
'@
Replace-Once $manager $mcpCfgOld $mcpCfgNew "configure_mcp_gateway 決策點硬鎖"

# 10. store 存檔：DPAPI 加密失敗中止存檔，絕不寫明文
#     （encode_store 改回 Option，見更新版 dpapi_store.rs；tier2 原插入行在此被替換）
$encodeOld = @'
  let json = crate::dpapi_store::encode_store(&json);
'@
$encodeNew = @'
  let Some(json) = crate::dpapi_store::encode_store(&json) else {
    // 自建版第三級修復：加密失敗就中止存檔，絕不退回明文寫入。
    eprintln!("[selfbuild] DPAPI 加密失敗，已中止 store 存檔（未寫入明文）");
    return;
  };
'@
Replace-Once $models $encodeOld $encodeNew "DPAPI 加密失敗中止存檔"

# 11. 橋接執行嘗試紀錄：shell_run 只記程式名＋命令長度，不記完整命令
#     （tier2 原插入的 summary 區塊在此被替換；log 控制字元清洗在 dpapi_store.rs）
$logOld = @'
            "shell_run" => arg1
              .get("command")
              .and_then(|v| v.as_str())
              .unwrap_or("")
              .to_string(),
'@
$logNew = @'
            "shell_run" => {
              // 自建版第三級修復：只記程式名與長度，避免命令中的 token/密碼明文入 log。
              let cmd = arg1.get("command").and_then(|v| v.as_str()).unwrap_or("");
              let first = cmd.split_whitespace().next().unwrap_or("");
              let prog = first.rsplit(['\\', '/']).next().unwrap_or(first);
              format!("program={} len={}", prog, cmd.chars().count())
            }
'@
Replace-Once $manager $logOld $logNew "橋接 log 只記 shell 程式名"

# 12. shell 危險命令黑名單擴充（仍只是批准視窗紅字警告，不是攔截）
$riskOld = @'
    const shellRisk = /\b(del|erase|rmdir|rd|format|shutdown|restart|reg\s+(add|delete)|net\s+user|powershell|pwsh|curl|wget|invoke-webrequest|iwr|certutil|bitsadmin|mshta|rundll32|takeown|icacls|diskpart|bcdedit|vssadmin)\b/i.test(shellCmd);
'@
$riskNew = @'
    const shellRisk = /\b(del|erase|rmdir|rd|rm|remove-item|format|shutdown|restart|reg\s+(add|delete)|net\s+user|netsh|powershell|pwsh|iex|invoke-expression|invoke-command|start-process|set-executionpolicy|cmd(\.exe)?|cscript|wscript|mshta|rundll32|regsvr32|curl|wget|invoke-webrequest|iwr|certutil|bitsadmin|takeown|icacls|diskpart|bcdedit|vssadmin|taskkill|wmic|sc\s+(stop|delete|config))\b/i.test(shellCmd);
'@
Replace-Once $mainTs $riskOld $riskNew "shell 黑名單擴充"

Write-Host "第三級 patch 全部套用完成。"
