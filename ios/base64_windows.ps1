# 在 Windows 上把证书和描述文件转成 base64，供 GitHub Actions 使用
#
# 用法（PowerShell）：
#   cd ios
#   .\base64_windows.ps1 -P12 "C:\path\cert.p12" -Profile "C:\path\profile.mobileprovision"
#
# 会生成 p12.txt 和 profile.txt，把内容整段贴进仓库的 Secrets 即可。

param(
    [Parameter(Mandatory = $true)][string]$P12,
    [Parameter(Mandatory = $false)][string]$Profile = "",
    [Parameter(Mandatory = $false)][string]$OutDir = "."
)

function To-B64([string]$path) {
    if (-not (Test-Path $path)) { throw "文件不存在: $path" }
    $bytes = [IO.File]::ReadAllBytes((Resolve-Path $path))
    return [Convert]::ToBase64String($bytes)
}

$b64 = To-B64 $P12
$out1 = Join-Path $OutDir "p12.txt"
[IO.File]::WriteAllText($out1, $b64, (New-Object Text.UTF8Encoding $false))
Write-Host ("已生成: " + $out1 + "  长度 " + $b64.Length)

if ($Profile -ne "") {
    $b64p = To-B64 $Profile
    $out2 = Join-Path $OutDir "profile.txt"
    [IO.File]::WriteAllText($out2, $b64p, (New-Object Text.UTF8Encoding $false))
    Write-Host ("已生成: " + $out2 + "  长度 " + $b64p.Length)
}

Write-Host ""
Write-Host "下一步：把 p12.txt / profile.txt 的完整内容贴到"
Write-Host "GitHub 仓库 Settings -> Secrets and variables -> Actions 里对应的 Secret"
