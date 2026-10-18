#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/agent/macos"
command -v xcodegen >/dev/null || { echo "需要 xcodegen（brew install xcodegen）" >&2; exit 1; }
xcodegen generate
xcodebuild -project AdaAgent.xcodeproj -scheme AdaAgentApp -configuration Release \
  -derivedDataPath "$ROOT/build/macos-agent" build
APP="$ROOT/build/macos-agent/Build/Products/Release/AdaAgent.app"
codesign --verify --deep --strict "$APP"
echo "built: $APP"
