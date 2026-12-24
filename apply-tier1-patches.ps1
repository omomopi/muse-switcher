# Muse Switcher 第一級安全加強 patch（釘版 v1.9.5 / commit a6b1ff9）
# 在 Fork 的 repo 根目錄執行；每處替換都驗證恰好命中一次，命中數不對就中止，不會默默套錯。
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

$models = "windows/src-tauri/src/models.rs"
$conf   = "windows/src-tauri/tauri.conf.json"

# 1. 自動檢查更新預設關
Replace-Once $models "auto_check_updates: true," "auto_check_updates: false," "auto_check_updates 預設關"

# 2. 改名＋獨立 identifier（獨立資料目錄，不與官方版共用登入資料）
Replace-Once $conf '"productName": "Muse Switcher"' '"productName": "Muse Switcher 自建版"' "改名自建版"
Replace-Once $conf '"identifier": "com.lucaisgrowing.muse-switcher"' '"identifier": "com.yeh.muse-switcher.selfbuild"' "獨立 identifier"

# 3. 載入設定時強制關閉高危功能（舊設定檔寫 true 也忽略）
#    想重新啟用某一項：刪掉對應那一行再重建。
$anchor = "  parsed.settings.relay_vault.normalize();"
$forced = @"
  // 自建版第一級加強：高危功能強制關閉
  parsed.settings.auto_approve = false;
  parsed.settings.auto_check_updates = false;
  parsed.settings.relay.enabled = false;
  parsed.settings.relay_vault.enabled = false;
  parsed.mcp_gateway_enabled = false;
$anchor
"@
Replace-Once $models $anchor $forced "高危功能強制關閉"

Write-Host "第一級 patch 全部套用完成。"
