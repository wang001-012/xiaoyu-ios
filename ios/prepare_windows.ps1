# 一键准备证书（Windows）。双击同目录的「一键准备证书.bat」即可运行。
#
# 做的事：
#   1. 弹框让你选 .p12 和 .mobileprovision
#   2. 自动读出描述文件名 / Team ID / Bundle ID / 到期时间
#   3. 生成 secrets.txt（6 个值排好顺序，复制粘贴用）
#   4. 打开 GitHub 新建仓库页面 + 打开本目录（方便拖拽上传）

param(
    [string]$P12 = "",
    [string]$Profile = "",
    [switch]$NoBrowser
)

$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Definition

function Pick-File([string]$title, [string]$filter) {
    Add-Type -AssemblyName System.Windows.Forms | Out-Null
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = $title
    $dlg.Filter = $filter
    $dlg.InitialDirectory = [Environment]::GetFolderPath("Desktop")
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.FileName }
    return ""
}

if ([string]::IsNullOrWhiteSpace($P12)) {
    $P12 = Pick-File "第 1 步：选择你的 p12 证书" "证书文件 (*.p12;*.pfx)|*.p12;*.pfx|所有文件 (*.*)|*.*"
}
if ([string]::IsNullOrWhiteSpace($P12)) { Write-Host "已取消（没有选 p12）"; exit 1 }

if ([string]::IsNullOrWhiteSpace($Profile)) {
    $Profile = Pick-File "第 2 步：选择描述文件 mobileprovision" "描述文件 (*.mobileprovision)|*.mobileprovision|所有文件 (*.*)|*.*"
}
if ([string]::IsNullOrWhiteSpace($Profile)) { Write-Host "已取消（没有选描述文件）"; exit 1 }

Write-Host ""
Write-Host "p12        : $P12"
Write-Host "描述文件   : $Profile"
Write-Host ""

# ---- 解析描述文件（它是 CMS 包着的 XML plist，切出 XML 段用正则取值）----
$profBytes = [IO.File]::ReadAllBytes($Profile)
$profText = [Text.Encoding]::UTF8.GetString($profBytes)

function Get-PlistString([string]$key) {
    $m = [regex]::Match($profText, "<key>\s*" + [regex]::Escape($key) + "\s*</key>\s*<string>([^<]*)</string>")
    if ($m.Success) { return $m.Groups[1].Value }
    return ""
}

$profName = Get-PlistString "Name"
$teamId = ""
$mTeam = [regex]::Match($profText, "<key>\s*TeamIdentifier\s*</key>\s*<array>\s*<string>([^<]+)</string>")
if ($mTeam.Success) { $teamId = $mTeam.Groups[1].Value }

$appId = ""
$mApp = [regex]::Match($profText, "<key>\s*application-identifier\s*</key>\s*<string>([^<]+)</string>")
if ($mApp.Success) { $appId = $mApp.Groups[1].Value }
$bundleId = ""
if ($appId.Contains(".")) {
    $parts = $appId.Split(".", 2)
    $bundleId = $parts[1]
}
$wildcard = $bundleId.EndsWith(".*")
$bundleForSecret = $bundleId
if ($wildcard) { $bundleForSecret = "com.xiaoyu.filmplayer" }

# 设备数与到期时间
$devCount = ([regex]::Matches($profText, "<key>\s*UDID\s*</key>")).Count
$allDevices = $profText -match "<key>\s*ProvisionsAllDevices\s*</key>\s*<true/>"
$expire = ""
$mExp = [regex]::Match($profText, "<key>\s*ExpirationDate\s*</key>\s*<date>([^<]+)</date>")
$daysLeft = 0
if ($mExp.Success) {
    $dt = [datetime]::Parse($mExp.Groups[1].Value).ToUniversalTime()
    $expire = $dt.ToString("yyyy-MM-dd")
    $daysLeft = [int]($dt - [datetime]::UtcNow).TotalDays
}

if ($allDevices) {
    $kind = "enterprise（企业证书，任意设备）"
    $method = "enterprise"
} elseif ($devCount -gt 0) {
    $kind = "ad-hoc / development（限 $devCount 台已注册设备）"
    $method = "ad-hoc"
} else {
    $kind = "App Store（只能上架商店）"
    $method = "ad-hoc"
}

# ---- base64 ----
$p12B64 = [Convert]::ToBase64String($profBytes)  # 占位，稍后覆盖
$p12B64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path $P12)))
$profB64 = [Convert]::ToBase64String($profBytes)

# ---- 写 secrets.txt ----
$lines = @()
$lines += "小宇影视 · 签名信息（填进 GitHub Secrets 用）"
$lines += ("=" * 56)
$lines += ""
$lines += "描述文件名（Profile Name）：" + $profName
$lines += "Team ID：" + $teamId
$lines += "Bundle ID：" + $bundleId + $(if ($wildcard) { "  ← 通配符证书，装哪个包都行" } else { "" })
$lines += "证书类型：" + $kind
$lines += "建议导出方式：" + $method
$lines += "到期时间：" + $expire + "（还剩 " + $daysLeft + " 天）"
$lines += ""
$lines += ("=" * 56)
$lines += "下面 6 个值，对应 GitHub 仓库 Settings → Secrets → Actions"
$lines += ("=" * 56)
$lines += ""
$lines += "TEAM_ID"
$lines += $teamId
$lines += ""
$lines += "PROFILE_NAME"
$lines += $profName
$lines += ""
$lines += "BUNDLE_ID"
$lines += $bundleForSecret
$lines += ""
$lines += "P12_PASSWORD"
$lines += "（填你 p12 的密码，这里读不出来）"
$lines += ""
$lines += "P12_BASE64"
$lines += $p12B64
$lines += ""
$lines += "PROFILE_BASE64"
$lines += $profB64
$lines += ""

$outFile = Join-Path $here "secrets.txt"
[IO.File]::WriteAllText($outFile, ($lines -join "`r`n"), (New-Object Text.UTF8Encoding $false))

Write-Host "描述文件名 : $profName"
Write-Host "Team ID    : $teamId"
Write-Host "Bundle ID  : $bundleId"
Write-Host "类型       : $kind"
Write-Host "到期       : $expire（剩 $daysLeft 天）"
Write-Host ""
Write-Host "已生成：$outFile" -ForegroundColor Green
Write-Host ""

if ($daysLeft -lt 0) {
    Write-Host "!! 这份描述文件已经过期，需要去 Apple 后台重新生成" -ForegroundColor Red
    Write-Host ""
}
if ($devCount -gt 0 -and -not $allDevices) {
    Write-Host "提示：这是限设备的证书，装之前确认 iPad 的 UDID 已在描述文件里（当前 $devCount 台）" -ForegroundColor Yellow
    Write-Host ""
}

# ---- 打开有用的页面 ----
if (-not $NoBrowser) {
    try { Start-Process "https://github.com/new" } catch {}
}
try { Start-Process explorer.exe $here } catch {}

Write-Host "接下来：" -ForegroundColor Cyan
Write-Host "  1. 浏览器里新建私有仓库（Private）"
Write-Host "  2. 把本文件夹的全部内容拖进网页上传（含 .github 目录）"
Write-Host "  3. Settings -> Secrets and variables -> Actions，照 secrets.txt 加 6 条"
Write-Host "  4. Actions -> Build iOS IPA -> Run workflow"
Write-Host "  5. 跑完在 Artifacts 下载 xiaoyu-ipa，解压就是 IPA"
Write-Host ""
Write-Host "按回车关闭"
Read-Host | Out-Null
