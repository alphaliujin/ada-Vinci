#!/usr/bin/env bash
# ADA-controller 本地开发构建脚本。
#
# 流程：XcodeGen 生成工程 → Debug 构建（产物位于仓库根 build/ada-controller）
# → 校验 App 包签名。构建完成后可直接运行生成的 App。
#
# 用法：cd ADA-controller && ./scripts/build.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_ROOT="$(cd "$ROOT/.." && pwd)/build/ada-controller"
cd "$ROOT"
command -v xcodegen >/dev/null || { echo "需要 xcodegen（brew install xcodegen）" >&2; exit 1; }
xcodegen generate
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp -configuration Debug \
  -derivedDataPath "$BUILD_ROOT" build
APP="$BUILD_ROOT/Build/Products/Debug/ADA-controller.app"
[[ -d "$APP" ]] || { echo "错误：构建产物不存在：$APP" >&2; exit 1; }
codesign --verify --deep --strict "$APP"
echo "built: $APP"
