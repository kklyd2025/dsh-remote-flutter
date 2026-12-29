# 一次性跑完项目所有本地校验：Node 语法、Node 测试、Flutter 分析、Flutter 测试。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\scripts\check-all.ps1
#   .\scripts\check-all.ps1 -SkipFlutter

param([switch]$SkipFlutter)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$failed = @()

function Invoke-Step {
  param([string]$Name, [scriptblock]$Action)
  Write-Host "==> $Name" -ForegroundColor Cyan
  & $Action
  if ($LASTEXITCODE -ne 0) { $script:failed += $Name }
}

Push-Location $root
try {
  Invoke-Step 'node --check' { node scripts/check-syntax.mjs }
  Invoke-Step 'node --test' { node --test test/*.test.mjs }
  if (-not $SkipFlutter) {
    Invoke-Step 'flutter analyze' { powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'flutter.ps1') analyze }
    Invoke-Step 'flutter test' { powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'flutter.ps1') test }
  }
} finally {
  Pop-Location
}

if ($failed.Count -gt 0) {
  Write-Host "`n失败：$($failed -join '、')" -ForegroundColor Red
  exit 1
}
Write-Host "`n全部校验通过" -ForegroundColor Green
