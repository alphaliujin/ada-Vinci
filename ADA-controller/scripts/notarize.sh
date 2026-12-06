#!/usr/bin/env bash
# ADA-controller 公证（notarization）脚本。
#
# 对 Developer ID 签名的发布产物执行 Apple 公证：
#   1. xcrun notarytool submit --wait（等待公证结果）；
#   2. xcrun stapler staple 把公证票据装订到 .app；
#   3. spctl --assess -vv 与 codesign --verify --deep --strict 复核。
#
# 凭据二选一（都没有时打印用法并以退出码 2 结束，绝不假装已公证）：
#   A. --keychain-profile <profile>
#      先用 notarytool 保存凭据：
#        xcrun notarytool store-credentials <profile> \
#          --apple-id <apple-id> --team-id <TEAMID> \
#          --password <app-specific-password>
#   B. 环境变量 NOTARY_KEY_ID、NOTARY_ISSUER_ID、NOTARY_KEY_PATH
#      指向 App Store Connect API 密钥（.p8），例如：
#        NOTARY_KEY_ID=ABC123DEFG \
#        NOTARY_ISSUER_ID=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx \
#        NOTARY_KEY_PATH=/path/to/AuthKey_ABC123DEFG.p8 \
#        ./scripts/notarize.sh ../dist/ADA-controller-0.1.0-universal.zip
#
# 用法：
#   cd ADA-controller
#   ./scripts/notarize.sh [--keychain-profile <profile>] [<zip 或 app 路径>]
#
# 参数：
#   <zip 或 app 路径>  默认 ../dist/ADA-controller-<version>-universal.zip。
#                      传入 zip 时，票据装订到同目录的 ADA-controller.app；
#                      传入 .app 时会临时压缩后提交。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$ROOT/.." && pwd)"
DIST="$REPO_ROOT/dist"
DEFAULT_APP="$DIST/ADA-controller.app"

PROFILE=""
TARGET=""

usage() {
  cat >&2 <<'EOF'
用法：scripts/notarize.sh [--keychain-profile <profile>] [<zip 或 app 路径>]

凭据（二选一）：
  --keychain-profile <profile>   notarytool 钥匙串配置（xcrun notarytool store-credentials 创建）
  或环境变量：
    NOTARY_KEY_ID=<key id> NOTARY_ISSUER_ID=<issuer id> NOTARY_KEY_PATH=<AuthKey_*.p8>

未提供任何凭据时不执行公证，退出码 2。
EOF
  exit 2
}

fail() {
  echo "错误：$*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --keychain-profile)
      [[ $# -ge 2 && -n "${2:-}" ]] || fail "--keychain-profile 需要一个参数"
      PROFILE="$2"
      shift 2
      ;;
    --keychain-profile=*)
      PROFILE="${1#*=}"
      [[ -n "$PROFILE" ]] || fail "--keychain-profile 需要一个非空参数"
      shift
      ;;
    -h|--help)
      usage
      ;;
    -*)
      echo "错误：未知参数 $1" >&2
      usage
      ;;
    *)
      [[ -z "$TARGET" ]] || fail "只能指定一个待公证路径（收到多个：$TARGET 与 $1）"
      TARGET="$1"
      shift
      ;;
  esac
done

# 凭据选择：命令行 profile 优先；否则要求三个环境变量齐全。
if [[ -n "$PROFILE" ]]; then
  CREDENTIAL_MODE="profile"
else
  MISSING=()
  [[ -n "${NOTARY_KEY_ID:-}" ]] || MISSING+=("NOTARY_KEY_ID")
  [[ -n "${NOTARY_ISSUER_ID:-}" ]] || MISSING+=("NOTARY_ISSUER_ID")
  [[ -n "${NOTARY_KEY_PATH:-}" ]] || MISSING+=("NOTARY_KEY_PATH")
  if [[ ${#MISSING[@]} -gt 0 ]]; then
    echo "错误：没有公证凭据（缺少：${MISSING[*]}），未执行任何公证操作。" >&2
    usage
  fi
  CREDENTIAL_MODE="api-key"
  [[ -f "$NOTARY_KEY_PATH" ]] || fail "API 密钥文件不存在：$NOTARY_KEY_PATH"
fi

# 解析默认目标：优先按 dist 中 App 的版本号拼出 zip 名；否则找唯一的 universal zip。
if [[ -z "$TARGET" ]]; then
  if [[ -f "$DEFAULT_APP/Contents/Info.plist" ]]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
      "$DEFAULT_APP/Contents/Info.plist")"
    TARGET="$DIST/ADA-controller-${VERSION}-universal.zip"
  else
    shopt -s nullglob
    ZIPS=("$DIST"/ADA-controller-*-universal.zip)
    shopt -u nullglob
    [[ ${#ZIPS[@]} -eq 1 ]] \
      || fail "未指定公证路径，且无法从 dist 推断（找到 ${#ZIPS[@]} 个 zip）。请显式传入 zip 或 app 路径"
    TARGET="${ZIPS[0]}"
  fi
fi

case "$TARGET" in
  *.zip)
    ZIP="$TARGET"
    [[ -f "$ZIP" ]] || fail "zip 不存在：$ZIP"
    APP="$(dirname "$ZIP")/ADA-controller.app"
    [[ -d "$APP" ]] || fail "zip 同目录下没有 ADA-controller.app，无法装订公证票据：$APP。
请先运行 scripts/release.sh 生成 App，或改为传入 .app 路径"
    ;;
  *.app)
    APP="${TARGET%/}"
    [[ -d "$APP" ]] || fail "App 不存在：$APP"
    # 临时 zip 放在 dist/ 内（gitignored），退出时只做非递归清理。
    mkdir -p "$DIST"
    TMP_DIR="$(mktemp -d "$DIST/.notarize.XXXXXX")"
    trap 'rm -f "$TMP_DIR/ADA-controller.zip"; rmdir "$TMP_DIR" 2>/dev/null || true' EXIT
    ZIP="$TMP_DIR/ADA-controller.zip"
    echo "==> 压缩 App 以便提交：$ZIP"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
    ;;
  *)
    fail "无法识别的路径（应为 .zip 或 .app）：$TARGET"
    ;;
esac

echo "==> 提交公证（等待 Apple 结果）"
if [[ "$CREDENTIAL_MODE" == "profile" ]]; then
  xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
else
  xcrun notarytool submit "$ZIP" \
    --key "$NOTARY_KEY_PATH" \
    --key-id "$NOTARY_KEY_ID" \
    --issuer "$NOTARY_ISSUER_ID" \
    --wait
fi

echo "==> 装订公证票据"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

echo "==> Gatekeeper 与签名复核"
spctl --assess -vv "$APP"
codesign --verify --deep --strict "$APP"

echo
echo "公证完成并通过复核：$APP"
