#!/usr/bin/env bash
# ADA-controller 发布产物校验脚本。
#
# 检查项：
#   - App 包与主可执行文件存在；
#   - 随包 helper（Contents/Helpers/ada-mcp）存在且可执行；
#   - App 主程序与 helper 均为 arm64 + x86_64 通用二进制；
#   - Info.plist 的 CFBundleIdentifier 为 com.ada-vinci.ADA-controller，
#     LSMinimumSystemVersion 以 14. 开头；
#   - codesign --verify --deep --strict 通过；
#   - 若为 Developer ID 签名：spctl --assess -vv 通过（已公证/可分发）；
#     否则报告 ad-hoc（未公证）。
#
# 用法：
#   cd ADA-controller
#   ./scripts/verify-app.sh ../dist/ADA-controller.app
#
# 输出 PASS/FAIL 汇总；任一检查失败时退出码为 1。
set -euo pipefail

usage() {
  echo "用法：scripts/verify-app.sh <ADA-controller.app 路径>" >&2
  exit 2
}

[[ $# -ge 1 && -n "${1:-}" ]] || usage
APP="${1%/}"

FAILURES=0

ok() {
  echo "  [OK]   $*"
}

bad() {
  echo "  [FAIL] $*"
  FAILURES=$((FAILURES + 1))
}

echo "校验 App：$APP"

# 1. 包结构
if [[ ! -d "$APP" ]]; then
  echo "  [FAIL] App 包不存在或不是目录"
  echo
  echo "FAIL：0 项通过，1 项失败"
  exit 1
fi
ok "App 包存在"

INFO_PLIST="$APP/Contents/Info.plist"
MAIN_BINARY="$APP/Contents/MacOS/ADA-controller"
HELPER="$APP/Contents/Helpers/ada-mcp"
ASKPASS_HELPER="$APP/Contents/Helpers/ada-ssh-askpass"

if [[ -f "$INFO_PLIST" ]]; then
  ok "Contents/Info.plist 存在"
else
  bad "缺少 Contents/Info.plist"
fi

if [[ -f "$MAIN_BINARY" ]]; then
  ok "主可执行文件存在：Contents/MacOS/ADA-controller"
else
  bad "缺少主可执行文件：Contents/MacOS/ADA-controller"
fi

if [[ -f "$HELPER" ]]; then
  if [[ -x "$HELPER" ]]; then
    ok "helper 存在且可执行：Contents/Helpers/ada-mcp"
  else
    bad "helper 存在但不可执行：Contents/Helpers/ada-mcp"
  fi
else
  bad "缺少随包 helper：Contents/Helpers/ada-mcp"
fi

if [[ -x "$ASKPASS_HELPER" ]]; then
  ok "askpass helper 存在且可执行：Contents/Helpers/ada-ssh-askpass"
else
  bad "缺少或不可执行：Contents/Helpers/ada-ssh-askpass"
fi

# 2. 通用二进制架构
check_archs() {
  local label="$1" binary="$2" archs missing=""
  if [[ ! -f "$binary" ]]; then
    bad "$label 二进制不存在，无法检查架构"
    return
  fi
  if ! archs="$(lipo -archs "$binary" 2>&1)"; then
    bad "$label 无法读取架构：$archs"
    return
  fi
  for arch in arm64 x86_64; do
    if [[ " $archs " != *" $arch "* ]]; then
      missing="${missing:+$missing }$arch"
    fi
  done
  if [[ -n "$missing" ]]; then
    bad "$label 缺少架构：$missing（实际：$archs）"
  else
    ok "$label 架构：$archs"
  fi
}

check_archs "主程序" "$MAIN_BINARY"
check_archs "ada-mcp helper" "$HELPER"
check_archs "ada-ssh-askpass helper" "$ASKPASS_HELPER"

# 硬化运行时检查（Developer ID 签名时执行；ad-hoc 自构建不要求）。
check_runtime() {
  local label="$1" binary="$2" info
  if [[ ! -f "$binary" ]]; then
    bad "$label 二进制不存在，无法检查 hardened runtime"
    return
  fi
  info="$(codesign -d --verbose=4 "$binary" 2>&1 || true)"
  if grep -q 'flags=.*runtime' <<<"$info"; then
    ok "$label hardened runtime 已启用"
  else
    bad "$label 未启用 hardened runtime（公证产物要求 runtime）"
  fi
}

# 3. Info.plist 关键字段
if [[ -f "$INFO_PLIST" ]]; then
  BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
    "$INFO_PLIST" 2>/dev/null || true)"
  if [[ "$BUNDLE_ID" == "com.ada-vinci.ADA-controller" ]]; then
    ok "CFBundleIdentifier = $BUNDLE_ID"
  else
    bad "CFBundleIdentifier 应为 com.ada-vinci.ADA-controller（实际：${BUNDLE_ID:-<缺失>}）"
  fi

  MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' \
    "$INFO_PLIST" 2>/dev/null || true)"
  if [[ "$MIN_OS" == 14.* ]]; then
    ok "LSMinimumSystemVersion = $MIN_OS"
  else
    bad "LSMinimumSystemVersion 应以 14. 开头（实际：${MIN_OS:-<缺失>}）"
  fi

  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
    "$INFO_PLIST" 2>/dev/null || true)"
  if [[ -n "$VERSION" ]]; then
    ok "版本：$VERSION（build $(
      /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO_PLIST" 2>/dev/null || true
    )）"
  else
    bad "缺少 CFBundleShortVersionString"
  fi
fi

# 4. 签名与 Gatekeeper
CODESIGN_INFO="$(codesign -dv --verbose=4 "$APP" 2>&1 || true)"
if CODESIGN_ERR="$(codesign --verify --deep --strict "$APP" 2>&1)"; then
  ok "codesign --verify --deep --strict 通过"
else
  bad "codesign 校验失败：$(tr '\n' ' ' <<<"$CODESIGN_ERR")"
fi

if grep -q 'Authority=Developer ID Application' <<<"$CODESIGN_INFO"; then
  ok "签名类型：Developer ID Application"
  check_runtime "主程序" "$MAIN_BINARY"
  check_runtime "ada-mcp helper" "$HELPER"
  check_runtime "ada-ssh-askpass helper" "$ASKPASS_HELPER"
  if SPCTL_OUT="$(spctl --assess -vv "$APP" 2>&1)"; then
    ok "Gatekeeper 评估通过：$(tr '\n' ' ' <<<"$SPCTL_OUT")"
  else
    bad "Gatekeeper 评估失败（可能未公证）：$(tr '\n' ' ' <<<"$SPCTL_OUT")"
  fi
else
  echo "  [--]   签名类型：ad-hoc (not notarized)，跳过 spctl 与 hardened runtime 检查"
fi

# 5. 汇总
echo
if [[ "$FAILURES" -eq 0 ]]; then
  echo "PASS：全部检查通过"
  exit 0
else
  echo "FAIL：$FAILURES 项检查未通过"
  exit 1
fi
