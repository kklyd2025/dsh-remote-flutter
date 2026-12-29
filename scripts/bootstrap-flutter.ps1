$ErrorActionPreference = 'Stop'
$mobile = Join-Path $PSScriptRoot '..\apps\mobile'
Push-Location $mobile
try {
    if (Get-Command flutter -ErrorAction SilentlyContinue) {
        flutter create . --project-name dsh_remote --org com.dshremote --platforms android,ios
        flutter pub get
    } else {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        docker run --rm `
          -e PUB_CACHE=/workspace/.tooling/pub-cache `
          -v "${root}:/workspace" `
          -w /workspace/apps/mobile `
          ghcr.io/cirruslabs/flutter:stable `
          flutter create . --project-name dsh_remote --org com.dshremote --platforms android,ios
    }
} finally {
    Pop-Location
}
