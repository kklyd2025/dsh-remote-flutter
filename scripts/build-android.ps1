# 构建 Android release APK 并输出到 dist/dsh-remote-android.apk。
# 未配置私有 keystore 时不会使用 debug 证书，而是输出 dsh-remote-android-unsigned.apk。
# 默认使用项目内置的 Flutter + .tooling/android-sdk 在本机构建（推荐）。
# 加 -Docker 则改用 ghcr.io/cirruslabs/flutter 镜像构建；注意镜像里的 Flutter
# 必须 >= 3.47（本工程依赖 material_ui），镜像过旧时构建会直接失败。
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File .\scripts\build-android.ps1
#   powershell -ExecutionPolicy Bypass -File .\scripts\build-android.ps1 -Docker
#   powershell -ExecutionPolicy Bypass -File .\scripts\build-android.ps1 -SelfHosted

param(
  [switch]$Docker,
  [switch]$SelfHosted,
  [string]$FlutterImage = 'ghcr.io/cirruslabs/flutter:stable'
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$apk = Join-Path $root 'apps/mobile/build/app/outputs/flutter-apk/app-release.apk'
$keyProperties = Join-Path $root 'apps/mobile/android/key.properties'
$signingEnvironment = @(
  $env:DSH_ANDROID_KEYSTORE,
  $env:DSH_ANDROID_STORE_PASSWORD,
  $env:DSH_ANDROID_KEY_ALIAS,
  $env:DSH_ANDROID_KEY_PASSWORD
)
$signingEnvironmentCount = ($signingEnvironment | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
if ($signingEnvironmentCount -gt 0 -and $signingEnvironmentCount -ne 4) {
  throw 'Android Release 签名环境变量不完整，必须同时提供 keystore、store password、alias 和 key password'
}
$expectsSigned = $signingEnvironmentCount -eq 4 -or (Test-Path -LiteralPath $keyProperties)
$mobileDefines = Join-Path $root '.release/mobile-defines.json'
$flutterReleaseArgs = @('build', 'apk', '--release')
$useManagedRelay = -not $SelfHosted -and (Test-Path -LiteralPath $mobileDefines)
if ($SelfHosted) {
  Write-Host '自托管版不预填中继地址。请扫描已配置中继的电脑插件生成的配对二维码。'
} elseif ($useManagedRelay) {
  $flutterReleaseArgs += "--dart-define-from-file=$mobileDefines"
} else {
  Write-Warning '未找到 .release/mobile-defines.json；此包不会预置托管 Relay。正式发行前请先运行 npm run distribution:configure'
}

if ($Docker) {
  $sdkVolume = 'dsh-remote-android-sdk'
  docker volume create $sdkVolume | Out-Null
  docker run --rm -v "${sdkVolume}:/persist" $FlutterImage sh -c 'if [ ! -d /persist/platform-tools ]; then cp -a /opt/android-sdk-linux/. /persist/; fi'
  if ($LASTEXITCODE -ne 0) { throw '准备 Android SDK 卷失败' }
  docker run --rm `
    -e PUB_CACHE=/workspace/.tooling/pub-cache `
    -e GRADLE_USER_HOME=/workspace/.tooling/gradle-cache `
    -e DSH_ANDROID_KEYSTORE `
    -e DSH_ANDROID_STORE_PASSWORD `
    -e DSH_ANDROID_KEY_ALIAS `
    -e DSH_ANDROID_KEY_PASSWORD `
    -v "${sdkVolume}:/opt/android-sdk-linux" `
    -v "${root}:/workspace" `
    -w /workspace/apps/mobile `
    $FlutterImage flutter build apk --release $(if ($useManagedRelay) { '--dart-define-from-file=/workspace/.release/mobile-defines.json' })
  if ($LASTEXITCODE -ne 0) { throw 'Docker 构建失败' }
} else {
  & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'flutter.ps1') @flutterReleaseArgs
  if ($LASTEXITCODE -ne 0) { throw '本机构建失败' }
}

if (-not (Test-Path -LiteralPath $apk)) { throw "找不到构建产物：$apk" }

$dist = Join-Path $root 'dist'
New-Item -ItemType Directory -Force -Path $dist | Out-Null
if ($expectsSigned) {
  $target = Join-Path $dist 'dsh-remote-android.apk'
} else {
  $target = Join-Path $dist 'dsh-remote-android-unsigned.apk'
}
Copy-Item -LiteralPath $apk -Destination $target -Force

Get-FileHash -Algorithm SHA256 -LiteralPath $target | Format-List

# 只有明确提供了发行凭据时才接受“已签名”产物。
$apksigner = Join-Path $root '.tooling/android-sdk/build-tools/36.0.0/apksigner.bat'
if ($expectsSigned -and (Test-Path -LiteralPath $apksigner)) {
  & $apksigner verify --verbose $target
  if ($LASTEXITCODE -ne 0) { throw 'APK 签名校验失败' }
} elseif ($expectsSigned) {
  Write-Warning "未找到 apksigner（$apksigner），无法复核发行签名"
} else {
  Write-Warning '未提供 Release keystore；已输出 unsigned APK，不能直接安装或上传商店'
}
