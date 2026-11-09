#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/agent/mac"
command -v xcodegen >/dev/null || { echo "需要 xcodegen（brew install xcodegen）" >&2; exit 1; }
xcodegen generate
xcodebuild -project AgentMac.xcodeproj -scheme AgentMacApp -configuration Release \
  -derivedDataPath "$ROOT/build/agent-mac" build
APP="$ROOT/build/agent-mac/Build/Products/Release/agent-mac.app"
codesign --verify --deep --strict "$APP"
echo "built: $APP"
