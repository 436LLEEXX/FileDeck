#!/usr/bin/env bash
# 运行核心逻辑单元测试（识别 / URL 校验 / 文件名 / 脱敏 / 画质策略）。
# 只依赖命令行 Swift 工具链，不需要打开 Xcode。

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT/Packages/BiliSaveCore"

# XCTest 在纯 Command Line Tools 下不可用，需要指向 Xcode 的框架目录
if [[ -z "${DEVELOPER_DIR:-}" ]] && [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

echo "▸ swift test"
# --disable-sandbox：iOS 27 的宏插件需要子沙箱，受限环境里嵌套沙箱会直接
# 报 "sandbox-exec: sandbox_apply: Operation not permitted"。
swift test --disable-sandbox 2>&1 | tail -20
