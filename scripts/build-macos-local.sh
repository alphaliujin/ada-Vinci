#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/local"
command -v xcodegen >/dev/null || { echo "需要 xcodegen（brew install xcodegen）" >&2; exit 1; }
xcodegen generate
xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -configuration Release \
  -derivedDataPath "$ROOT/build/macos-local" build
APP="$ROOT/build/macos-local/Build/Products/Release/AdaLocal.app"
codesign --verify --deep --strict "$APP"
echo "built: $APP"
