#!/usr/bin/env bash
# 一次性清理：把 dist/ 下打包进去的真实 agent 配置替换为占位示例。
# 真实配置里的 token 已视为泄露，须在 relay 侧轮换；本脚本只负责移除静态副本。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
EXAMPLE='{"relayURL": "https://your-relay.example.com", "token": "A-<machine-token>", "name": "office"}'

[ -d "$DIST" ] || exit 0

sanitize_zip() {
  local archive=$1 members m dir example tmp
  members=$(unzip -Z1 "$archive" 2>/dev/null | grep -E '(^|/)agent-(win|linux)\.json$' || true)
  [ -n "$members" ] || return 0
  tmp=$(mktemp -d)
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    dir=$(dirname "$m")
    example="$m.example"
    mkdir -p "$tmp/$dir"
    printf '%s\n' "$EXAMPLE" > "$tmp/$example"
    (cd "$tmp" && zip -q "$archive" "$example")
    zip -qd "$archive" "$m"
    echo "sanitized $archive::$m"
  done <<< "$members"
  rm -rf "$tmp"
}

sanitize_tar() {
  local archive=$1 tmp
  tar -tzf "$archive" 2>/dev/null | grep -qE '(^|/)agent-(win|linux)\.json$' || return 0
  tmp=$(mktemp -d)
  tar -xzf "$archive" -C "$tmp"
  find "$tmp" -type f -name 'agent-win.json' -o -type f -name 'agent-linux.json' | while IFS= read -r f; do
    printf '%s\n' "$EXAMPLE" > "$f.example"
    rm -f "$f"
    echo "sanitized $archive::${f#"$tmp"/}"
  done
  (cd "$tmp" && tar -czf "$archive" *)
  rm -rf "$tmp"
}

while IFS= read -r archive; do
  sanitize_zip "$archive"
done < <(find "$DIST" -type f -name '*.zip' | sort)
while IFS= read -r archive; do
  sanitize_tar "$archive"
done < <(find "$DIST" -type f -name '*.tar.gz' | sort)

find "$DIST" -type f \( -name 'agent-win.json' -o -name 'agent-linux.json' \) | while IFS= read -r cfg; do
  printf '%s\n' "$EXAMPLE" > "$cfg.example"
  rm -f "$cfg"
  echo "sanitized ${cfg#"$ROOT"/}"
done
