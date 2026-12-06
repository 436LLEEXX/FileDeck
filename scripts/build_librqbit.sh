#!/usr/bin/env bash
# 编译 librqbit FFI 静态库，按目标架构产出到 vendor/BiliRqbit/。
#
# 用法：
#   scripts/build_librqbit.sh              # 默认 device
#   scripts/build_librqbit.sh simulator    # 模拟器
#   scripts/build_librqbit.sh all          # 两者都编，并生成 xcframework
#
# 前置：Rust 工具链（~/.cargo/bin）+ iOS targets。cargo 必须带
# DEVELOPER_DIR 才能让 cc-rs 找到 iphoneos SDK（见项目长期记忆）。

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE="$ROOT/Packages/BiliRqbit/rust"
OUT="$ROOT/vendor/BiliRqbit"
TARGET="${1:-device}"

export PATH="$HOME/.cargo/bin:$PATH"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export IPHONEOS_DEPLOYMENT_TARGET=17.0

build_for() {
  local triple="$1"
  echo "▸ 编译 $triple …"
  (cd "$CRATE" && cargo build --release --target "$triple")
}

# 模拟器需要 arm64 + x86_64 双架构（fat），否则 generic iOS Simulator 构建
# 在 Intel/Apple Silicon 两种模拟器上都会缺一个架构。
build_sim_fat() {
  build_for aarch64-apple-ios-sim
  build_for x86_64-apple-ios
  mkdir -p "$CRATE/target/fat-sim"
  lipo -create \
    "$CRATE/target/aarch64-apple-ios-sim/release/libbilisave_rqbit.a" \
    "$CRATE/target/x86_64-apple-ios/release/libbilisave_rqbit.a" \
    -output "$CRATE/target/fat-sim/libbilisave_rqbit.a"
  echo "▸ 已合并 fat 模拟器库"
}

case "$TARGET" in
  device)
    build_for aarch64-apple-ios
    mkdir -p "$OUT/device"
    cp "$CRATE/target/aarch64-apple-ios/release/libbilisave_rqbit.a" "$OUT/device/"
    cp "$ROOT/Packages/BiliRqbit/include/bilisave_rqbit.h" "$OUT/device/"
    ls -lh "$OUT/device/libbilisave_rqbit.a"
    ;;
  simulator)
    build_sim_fat
    mkdir -p "$OUT/simulator"
    cp "$CRATE/target/fat-sim/libbilisave_rqbit.a" "$OUT/simulator/"
    cp "$ROOT/Packages/BiliRqbit/include/bilisave_rqbit.h" "$OUT/simulator/"
    ls -lh "$OUT/simulator/libbilisave_rqbit.a"
    ;;
  all)
    build_for aarch64-apple-ios
    build_sim_fat
    # 组装 xcframework（静态库 + 头文件形态）
    rm -rf "$OUT/BiliRqbit.xcframework"
    mkdir -p "$OUT/BiliRqbit.xcframework/ios-arm64/Headers" \
             "$OUT/BiliRqbit.xcframework/ios-arm64_x86_64-simulator/Headers"
    cp "$CRATE/target/aarch64-apple-ios/release/libbilisave_rqbit.a" \
       "$OUT/BiliRqbit.xcframework/ios-arm64/"
    cp "$CRATE/target/fat-sim/libbilisave_rqbit.a" \
       "$OUT/BiliRqbit.xcframework/ios-arm64_x86_64-simulator/"
    cp "$ROOT/Packages/BiliRqbit/include/bilisave_rqbit.h" \
       "$OUT/BiliRqbit.xcframework/ios-arm64/Headers/"
    cp "$ROOT/Packages/BiliRqbit/include/bilisave_rqbit.h" \
       "$OUT/BiliRqbit.xcframework/ios-arm64_x86_64-simulator/Headers/"
    # 静态库 xcframework 需要 modulemap 才能被 Xcode 作为 framework 依赖链接
    cat > "$OUT/BiliRqbit.xcframework/ios-arm64/Headers/module.modulemap" <<'MM'
module BiliRqbit {
    header "bilisave_rqbit.h"
    export *
}
MM
    cp "$OUT/BiliRqbit.xcframework/ios-arm64/Headers/module.modulemap" \
       "$OUT/BiliRqbit.xcframework/ios-arm64_x86_64-simulator/Headers/"
    cat > "$OUT/BiliRqbit.xcframework/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundlePackageType</key><string>XFWK</string>
  <key>XCFrameworkFormatVersion</key><string>1.0</string>
  <key>AvailableLibraries</key>
  <array>
    <dict>
      <key>LibraryIdentifier</key><string>ios-arm64</string>
      <key>LibraryPath</key><string>libbilisave_rqbit.a</string>
      <key>SupportedArchitectures</key><array><string>arm64</string></array>
      <key>SupportedPlatform</key><string>ios</string>
      <key>HeadersPath</key><string>Headers</string>
    </dict>
    <dict>
      <key>LibraryIdentifier</key><string>ios-arm64_x86_64-simulator</string>
      <key>LibraryPath</key><string>libbilisave_rqbit.a</string>
      <key>SupportedArchitectures</key><array><string>arm64</string><string>x86_64</string></array>
      <key>SupportedPlatform</key><string>ios</string>
      <key>SupportedPlatformVariant</key><string>simulator</string>
      <key>HeadersPath</key><string>Headers</string>
    </dict>
  </array>
</dict>
</plist>
PLIST
    echo "▸ xcframework 已生成：$OUT/BiliRqbit.xcframework"
    du -sh "$OUT/BiliRqbit.xcframework"
    ;;
  *)
    echo "未知目标：$TARGET（device / simulator / all）" >&2
    exit 2
    ;;
esac
