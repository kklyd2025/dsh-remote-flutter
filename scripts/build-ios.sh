#!/usr/bin/env bash
# 在 macOS 上产出 iOS 安装包（必须在装有 Xcode 的 Mac 上运行）。
#
#   bash scripts/build-ios.sh                  # 无签名 IPA，供 Sideloadly/AltStore 自签安装
#   bash scripts/build-ios.sh --signed         # 需要先用 Xcode 配好 Team 与描述文件
#
# 产物：
#   dist/dsh-remote-ios-unsigned.ipa           （--signed 时为 dist/dsh-remote-ios.ipa）
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root/apps/mobile"

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "未找到 xcodebuild：iOS 包只能在装有 Xcode 的 macOS 上构建。" >&2
  exit 1
fi

signed=0
for arg in "$@"; do
  case "$arg" in
    --signed) signed=1 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "未知参数：$arg" >&2; exit 2 ;;
  esac
done

dist="$root/dist"
mkdir -p "$dist"
defines=()
if [ -f "$root/.release/mobile-defines.json" ]; then
  defines+=("--dart-define-from-file=$root/.release/mobile-defines.json")
else
  echo "警告：未找到 .release/mobile-defines.json；此包不会预置托管 Relay。正式发行前请先运行 npm run distribution:configure" >&2
fi

if [ ! -f Podfile ]; then
  # 本项目用 Swift Package Manager 集成插件（仓库里没有 Podfile）；新机器上先显式打开。
  flutter config --enable-swift-package-manager >/dev/null
fi

flutter pub get

if [ "$signed" -eq 1 ]; then
  # 签名需要 Xcode 里已选好 Team，或通过环境变量提供签名身份。
  flutter build ipa --release "${defines[@]}"
  cp build/ios/ipa/*.ipa "$dist/dsh-remote-ios.ipa"
  artifact="$dist/dsh-remote-ios.ipa"
else
  flutter build ios --release --no-codesign "${defines[@]}"
  app="build/ios/iphoneos/Runner.app"
  [ -d "$app" ] || { echo "构建产物缺失：$app" >&2; exit 1; }

  work="$dist/.ipa-payload"
  rm -rf "$work"
  mkdir -p "$work/Payload"
  cp -R "$app" "$work/Payload/Runner.app"
  rm -f "$dist/dsh-remote-ios-unsigned.ipa"
  (cd "$work" && zip -qry "$dist/dsh-remote-ios-unsigned.ipa" Payload)
  rm -rf "$work"
  artifact="$dist/dsh-remote-ios-unsigned.ipa"
fi

echo
echo "产物：$artifact"
echo "大小：$(du -h "$artifact" | cut -f1)"
if command -v shasum >/dev/null 2>&1; then
  shasum -a 256 "$artifact"
fi
if [ "$signed" -eq 0 ]; then
  echo
  echo "这是未签名包，不能直接装到设备：用 Windows 上的 Sideloadly / AltStore，"
  echo "或 macOS 上的 Xcode 以你的 Apple ID 重签后再安装。详见 docs/IOS_BUILD.md。"
fi
