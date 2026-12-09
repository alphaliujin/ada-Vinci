#!/usr/bin/env bash
# ADA-controller 发布构建脚本。
#
# 流程：
#   1. XcodeGen 生成工程；
#   2. Release 归档（arm64 + x86_64 通用二进制，产物在 build/ 下）；
#   3. 若设置了 DEVELOPER_ID（codesign 身份，例如
#      "Developer ID Application: Your Name (TEAMID)"）：先用同一身份、
#      硬化运行时（--options runtime）与时间戳重签嵌套的 ada-mcp helper，
#      再重签 App，然后用 ExportOptions.plist（method=developer-id）导出；
#      未设置时：直接复制归档中 ad-hoc 签名的 App，并明确提示不可公证；
#   4. 输出 dist/ADA-controller.app 与
#      dist/ADA-controller-<version>-universal.zip；
#   5. 校验 App 与 helper 同时包含 arm64 与 x86_64，否则失败退出。
#
# 用法：
#   cd ADA-controller
#   ./scripts/release.sh                                   # ad-hoc（自用）
#   DEVELOPER_ID="Developer ID Application: 名称 (TEAMID)" ./scripts/release.sh
#
# 说明：
# - DEVELOPER_ID 必须是钥匙串中已安装的 Developer ID Application 证书身份；
#   Developer ID 路径需要访问 Apple 时间戳服务器（--timestamp）。
# - 公证不在本脚本中进行；签名完成后运行 scripts/notarize.sh。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$ROOT/.." && pwd)"
DIST="$REPO_ROOT/dist"
PROJECT="$ROOT/ADA-controller.xcodeproj"
SCHEME="AdaControllerApp"
ARCHIVE_PATH="$ROOT/build/ADA-controller.xcarchive"
DERIVED_DATA="$ROOT/build"
ARCHIVE_APP="$ARCHIVE_PATH/Products/Applications/ADA-controller.app"
APP="$DIST/ADA-controller.app"

fail() {
  echo "错误：$*" >&2
  exit 1
}

# 断言最终分发的 Mach-O 已启用硬化运行时（公证的硬性前提）。
assert_runtime() {
  local label="$1" binary="$2" info
  [[ -f "$binary" ]] || fail "$label 不存在：$binary"
  info="$(codesign -d --verbose=4 "$binary" 2>&1 || true)"
  if ! grep -q 'flags=.*runtime' <<<"$info"; then
    fail "$label 未启用 hardened runtime（发布/公证要求 --options runtime）：$binary"
  fi
  echo "    $label：hardened runtime 已启用"
}

echo "==> 检查工具链"
command -v xcodegen >/dev/null 2>&1 || fail "需要 xcodegen（brew install xcodegen）"
command -v xcodebuild >/dev/null 2>&1 || fail "需要 xcodebuild（安装 Xcode 并运行 xcode-select）"
command -v lipo >/dev/null 2>&1 || fail "需要 lipo（Xcode Command Line Tools）"

echo "==> 生成 Xcode 工程"
cd "$ROOT"
xcodegen generate

echo "==> Release 归档（arm64 + x86_64）"
xcodebuild archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  -archivePath "$ARCHIVE_PATH" \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO

[[ -d "$ARCHIVE_APP" ]] || fail "归档产物不存在：$ARCHIVE_APP"

echo "==> 准备 dist 目录"
mkdir -p "$DIST"
rm -rf "$APP"
rm -f "$DIST"/ADA-controller-*-universal.zip

if [[ -n "${DEVELOPER_ID:-}" ]]; then
  echo "==> Developer ID 签名：$DEVELOPER_ID"
  for helper in ada-mcp ada-ssh-askpass; do
    HELPER="$ARCHIVE_APP/Contents/Helpers/$helper"
    [[ -f "$HELPER" ]] || fail "归档中缺少 $helper helper：$HELPER"
    # 先签嵌套 helper，再签 App：否则 App 的资源封印会记录未签名的 helper。
    codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$HELPER"
  done
  codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$ARCHIVE_APP"

  EXPORT_OPTIONS="$ROOT/build/ExportOptions.plist"
  TEAM_ID="$(
    codesign -dv --verbose=4 "$ARCHIVE_APP" 2>&1 \
      | sed -n 's/^TeamIdentifier=//p' | head -n 1
  )" || true
  cat >"$EXPORT_OPTIONS" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>destination</key>
    <string>export</string>
</dict>
</plist>
EOF
  # 用 PlistBuddy 写入字符串，避免身份名中的特殊字符破坏 XML。
  /usr/libexec/PlistBuddy -c "Add :signingCertificate string $DEVELOPER_ID" \
    "$EXPORT_OPTIONS" >/dev/null
  if [[ -n "$TEAM_ID" && "$TEAM_ID" != "not set" ]]; then
    /usr/libexec/PlistBuddy -c "Add :teamID string $TEAM_ID" "$EXPORT_OPTIONS" >/dev/null
  fi

  echo "==> 导出 Developer ID 签名的 App"
  # exportPath 使用 build/ 下的空目录，避免与 dist/ 中的旧产物冲突。
  EXPORT_DIR="$ROOT/build/export"
  rm -rf "$EXPORT_DIR"
  mkdir -p "$EXPORT_DIR"
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$EXPORT_DIR" \
    -exportOptionsPlist "$EXPORT_OPTIONS"
  EXPORTED_APP="$EXPORT_DIR/ADA-controller.app"
  [[ -d "$EXPORTED_APP" ]] || fail "导出后未找到 App：$EXPORTED_APP"

  # exportArchive 会按 target 的签名设置重新签名导出产物。Release 已启用
  # ENABLE_HARDENED_RUNTIME，但为防止导出环节覆盖归档中的签名选项，这里对
  # 导出产物再按 helper → App 顺序重签一次，确保最终分发物带硬化运行时。
  for helper in ada-mcp ada-ssh-askpass; do
    EXPORTED_HELPER="$EXPORTED_APP/Contents/Helpers/$helper"
    [[ -f "$EXPORTED_HELPER" ]] || fail "导出产物缺少 $helper helper：$EXPORTED_HELPER"
    codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$EXPORTED_HELPER"
  done
  codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$EXPORTED_APP"

  ditto "$EXPORTED_APP" "$APP"
  [[ -d "$APP" ]] || fail "复制导出产物失败：$APP"
else
  echo "==> 未设置 DEVELOPER_ID：产物为 ad-hoc 签名（无法公证，仅限自用/内部分发）"
  ditto "$ARCHIVE_APP" "$APP"
fi

echo "==> 校验签名"
codesign --verify --deep --strict "$APP"

echo "==> 校验通用二进制"
check_archs() {
  local label="$1" binary="$2" archs missing=""
  [[ -f "$binary" ]] || fail "$label 不存在：$binary"
  archs="$(lipo -archs "$binary")" || fail "$label 无法读取架构：$binary"
  for arch in arm64 x86_64; do
    if [[ " $archs " != *" $arch "* ]]; then
      missing="${missing:+$missing }$arch"
    fi
  done
  if [[ -n "$missing" ]]; then
    fail "$label 缺少架构：$missing（实际：$archs）"
  fi
  echo "    $label：$archs"
}

APP_BINARY="$APP/Contents/MacOS/ADA-controller"
check_archs "ADA-controller" "$APP_BINARY"
for helper in ada-mcp ada-ssh-askpass; do
  check_archs "$helper" "$APP/Contents/Helpers/$helper"
done

if [[ -n "${DEVELOPER_ID:-}" ]]; then
  echo "==> 校验 hardened runtime（Developer ID 发布要求）"
  assert_runtime "ADA-controller" "$APP_BINARY"
  for helper in ada-mcp ada-ssh-askpass; do
    assert_runtime "$helper" "$APP/Contents/Helpers/$helper"
  done
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
  "$APP/Contents/Info.plist")"
[[ -n "$VERSION" ]] || fail "无法从 Info.plist 读取 CFBundleShortVersionString"

ZIP="$DIST/ADA-controller-${VERSION}-universal.zip"
echo "==> 制作分发 zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

echo
echo "完成："
echo "  App:      $APP"
echo "  版本:     $VERSION"
echo "  Zip:      $ZIP"
if [[ -n "${DEVELOPER_ID:-}" ]]; then
  echo "  签名:     Developer ID（可继续运行 scripts/notarize.sh 公证）"
else
  echo "  签名:     ad-hoc（不可公证；分发到其他 Mac 需按 README 处理 Gatekeeper）"
fi
