#!/usr/bin/env bash
# 在 macOS 上一键生成未签名 IPA：scripts/build-ipa.sh
set -euo pipefail

cd "$(dirname "$0")/.."

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "未找到 xcodegen，正在通过 Homebrew 安装…"
  brew install xcodegen
fi

xcodegen generate

xcodebuild \
  -project WatchCam.xcodeproj \
  -scheme WatchCam \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

rm -rf build/Payload
mkdir -p build/Payload
cp -R build/Build/Products/Release-iphoneos/WatchCam.app build/Payload/
rm -f build/WatchCam-unsigned.ipa
(cd build && zip -qry WatchCam-unsigned.ipa Payload)

echo "完成：build/WatchCam-unsigned.ipa"
