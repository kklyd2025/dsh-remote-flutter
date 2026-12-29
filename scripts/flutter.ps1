# 在本机运行项目内置的 Flutter SDK。
#
# 这台机器的全局 %APPDATA%/%LOCALAPPDATA%/%TEMP% 对子进程不可写，Flutter 与
# Dart analysis server 会因此启动失败，所以这里把工具链状态全部重定向到
# 项目内的 .tooling 目录，并给内置 Flutter 仓库声明进程级 git safe.directory
# （SDK 目录属主与当前用户不一致）。只影响本次进程，不改全局配置。
#
# 用法：
#   .\scripts\flutter.ps1 pub get
#   .\scripts\flutter.ps1 analyze
#   .\scripts\flutter.ps1 test
#   .\scripts\flutter.ps1 build apk --release

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$tooling = Join-Path $root '.tooling'
$flutter = Join-Path $tooling 'flutter\bin\flutter.bat'
if (-not (Test-Path -LiteralPath $flutter)) {
  throw "找不到内置 Flutter SDK：$flutter。请先解压 .tooling/flutter_windows_*-stable.zip。"
}

$env:PUB_CACHE = Join-Path $tooling 'pub-cache'
$env:APPDATA = Join-Path $tooling 'appdata'
$env:LOCALAPPDATA = Join-Path $tooling 'localappdata'
$env:GRADLE_USER_HOME = Join-Path $tooling 'gradle-cache'
$env:TEMP = Join-Path $tooling 'temp'
$env:TMP = $env:TEMP
foreach ($directory in @($env:PUB_CACHE, $env:APPDATA, $env:LOCALAPPDATA, $env:GRADLE_USER_HOME, $env:TEMP)) {
  New-Item -ItemType Directory -Force -Path $directory | Out-Null
}

# 让内置 Flutter 的版本探测能读取它自己的 git 仓库。
$env:GIT_CONFIG_COUNT = '1'
$env:GIT_CONFIG_KEY_0 = 'safe.directory'
$env:GIT_CONFIG_VALUE_0 = (Join-Path $tooling 'flutter').Replace('\', '/')

# Android 构建：优先使用项目内 SDK；local.properties 里若残留别的机器路径就改写。
$androidSdk = Join-Path $tooling 'android-sdk'
if (Test-Path -LiteralPath $androidSdk) {
  $env:ANDROID_HOME = $androidSdk
  $env:ANDROID_SDK_ROOT = $androidSdk
  # 调试签名密钥与 AVD 等用户级状态同样落在项目内，避免全局 %USERPROFILE% 不可写。
  $env:ANDROID_USER_HOME = Join-Path $tooling 'android-user'
  New-Item -ItemType Directory -Force -Path $env:ANDROID_USER_HOME | Out-Null
  $localProperties = Join-Path $root 'apps\mobile\android\local.properties'
  if (Test-Path -LiteralPath $localProperties) {
    $lines = Get-Content -LiteralPath $localProperties
    $current = ($lines | Where-Object { $_ -like 'sdk.dir=*' } | Select-Object -First 1)
    $sdkDir = if ($current) { $current.Substring(8) } else { '' }
    if (-not $sdkDir -or -not (Test-Path -LiteralPath $sdkDir)) {
      $updated = $lines | Where-Object { $_ -notlike 'sdk.dir=*' }
      $updated += "sdk.dir=$($androidSdk.Replace('\', '/'))"
      Set-Content -LiteralPath $localProperties -Value $updated -Encoding ASCII
    }
  }
}

# Gradle/AGP 需要 JDK 17+；没显式配置时用一个常见安装位置兜底。
if (-not $env:JAVA_HOME) {
  foreach ($candidate in @('C:\Program Files\Java\jdk-17', 'C:\Program Files\Java\jdk-21')) {
    if (Test-Path -LiteralPath $candidate) {
      $env:JAVA_HOME = $candidate
      break
    }
  }
}

Push-Location (Join-Path $root 'apps\mobile')
try {
  & $flutter @args
  exit $LASTEXITCODE
} finally {
  Pop-Location
}
