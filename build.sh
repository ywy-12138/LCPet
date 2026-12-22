#!/bin/bash
# LCPet 本地构建（未签名 dylib）。需要 macOS + Xcode（iPhoneOS SDK）。
set -e
cd "$(dirname "$0")"
SDK="${IOS_SDK:-$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || echo /private/tmp/ios-sdks/iPhoneOS16.5.sdk)}"
if [ ! -d "$SDK" ]; then
  echo "找不到 iPhoneOS SDK: $SDK" >&2
  echo "请在 macOS 上安装 Xcode，或用 GitHub Actions 构建（见 .github/workflows/build.yml）" >&2
  exit 1
fi
clang -arch arm64 -isysroot "$SDK" -miphoneos-version-min=15.0 \
  -dynamiclib -fobjc-arc \
  -framework UIKit -framework Foundation -framework QuartzCore \
  -framework UserNotifications -framework CoreGraphics \
  -install_name @rpath/LCPet.dylib \
  -o LCPet.dylib LCPet.m LCPetEngine.c
file LCPet.dylib
echo "OK: LCPet.dylib（未签名，放入 LiveContainer Tweaks 后点击签名）"
