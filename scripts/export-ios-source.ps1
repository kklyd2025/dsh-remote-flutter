param([string]$Output)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$dist = Join-Path $root 'dist'
if ([string]::IsNullOrWhiteSpace($Output)) {
  $Output = Join-Path $dist 'dsh-remote-ios-src.zip'
}
$path = [System.IO.Path]::GetFullPath($Output)
if ([System.IO.Path]::GetDirectoryName($path) -ne $dist -or [System.IO.Path]::GetExtension($path) -ne '.zip') {
  throw '输出应为项目 dist 目录下的 ZIP 文件。'
}
if ((git -C $root rev-parse --show-toplevel) -ne $root.Replace('\','/')) {
  throw '请从独立的 dsh-remote-flutter Git 仓库导出。'
}
New-Item -ItemType Directory -Force -Path $dist | Out-Null
# 仅导出已提交的移动端工程及构建说明，避免打包本地缓存和未提交的签名配置。
git -C $root archive --format=zip --prefix=dsh-remote/ -o $path HEAD -- apps/mobile scripts/build-ios.sh README.md
if ($LASTEXITCODE -ne 0) { throw 'Git 导出失败。' }
Get-FileHash -LiteralPath $path -Algorithm SHA256
