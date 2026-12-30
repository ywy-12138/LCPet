#!/bin/bash
# LCPet 本地构建（未签名 dylib，双模式）。需要 macOS + Xcode（iPhoneOS SDK）。
# 产物两份，同一套源码：
#   LCPet.dylib       宿主版 → LiveContainer 的 Tweaks/UIAddOns/
#   LCPetGuest.dylib  guest 版 → LiveContainer 的 Tweaks/global/
# guest 版类名加 Guest 前缀：新版 LC 宿主会同时加载 global 与 UIAddOns，
# 类名不改会重复注册；guest 版在宿主进程里也会直接退出不启动。
set -e
cd "$(dirname "$0")"
SDK="${IOS_SDK:-$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || echo /private/tmp/ios-sdks/iPhoneOS16.5.sdk)}"
if [ ! -d "$SDK" ]; then
  echo "找不到 iPhoneOS SDK: $SDK" >&2
  echo "请在 macOS 上安装 Xcode，或用 GitHub Actions 构建（见 .github/workflows/build.yml）" >&2
  exit 1
fi
build_one() {
  local out="$1"; shift
  clang -arch arm64 -isysroot "$SDK" -miphoneos-version-min=15.0 \
    -dynamiclib -fobjc-arc -fvisibility=hidden "$@" \
    -framework UIKit -framework Foundation -framework QuartzCore \
    -framework UserNotifications -framework CoreGraphics \
    -install_name "@rpath/$out" \
    -o "$out" LCPet.m LCPetEngine.c
  file "$out"
}
build_one LCPet.dylib
build_one LCPetGuest.dylib -DLCPET_GUEST_BUILD
echo "OK: LCPet.dylib（→ Tweaks/UIAddOns）+ LCPetGuest.dylib（→ Tweaks/global）"
echo "两份都未签名，放入 LiveContainer 后分别点击签名，更新时两份一起换。"
