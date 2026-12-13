#!/usr/bin/env bash
# 发布包检查：dist/ 里的 agent 包只允许 *.json.example 占位配置，
# 绝不允许携带 agent-*.json / config.json 等真实配置（其中可能含 token）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
fail=0

note() { printf '%s\n' "$*" >&2; }

check_member() {
  local archive=$1 member=$2
  case "$member" in
    *.json)
      case "$member" in
        *.json.example|*.example.json) ;;
        *)
          note "FAIL: $archive 含非示例 JSON：$member"
          fail=1
          ;;
      esac
      ;;
  esac
}

check_json_token() {
  local archive=$1 member=$2
  case "$member" in
    *.json|*.json.example) ;;
    *) return 0 ;;
  esac
  # 只匹配 token 字段的 64 位 hex 或 A-/C- 前缀真实值；示例占位符不会命中。
  if unzip -p "$archive" "$member" 2>/dev/null |
    grep -aqE '"(token|client_token|admin_token)"[[:space:]]*:[[:space:]]*"([0-9a-fA-F]{64}|[AC]-[0-9a-fA-F]{40,})"'; then
    note "FAIL: $archive::$member 含真实格式 token"
    fail=1
  fi
}

if [ -d "$DIST" ]; then
  while IFS= read -r archive; do
    [ -n "$archive" ] || continue
    while IFS= read -r member; do
      [ -n "$member" ] || continue
      check_member "$archive" "$member"
      check_json_token "$archive" "$member"
    done < <(unzip -Z1 "$archive" 2>/dev/null || true)
  done < <(find "$DIST" -type f -name '*.zip' | sort)

  while IFS= read -r archive; do
    [ -n "$archive" ] || continue
    while IFS= read -r member; do
      [ -n "$member" ] || continue
      check_member "$archive" "$member"
    done < <(tar -tzf "$archive" 2>/dev/null || true)
  done < <(find "$DIST" -type f -name '*.tar.gz' | sort)

  # 未打包的散落配置同样不能留在 dist/（可能被后续打包脚本直接收进去）。
  while IFS= read -r loose; do
    [ -n "$loose" ] || continue
    case "$loose" in
      *.example.json|*.json.example) ;;
      *)
        note "FAIL: dist/ 含未示例化的 JSON：${loose#"$ROOT"/}"
        fail=1
        ;;
    esac
  done < <(find "$DIST" -type f -name '*.json' | sort)
fi

if [ "$fail" -ne 0 ]; then
  note "发布包检查失败：请移除真实配置，只保留 *.json.example 占位文件。"
  exit 1
fi
note "发布包检查通过：未发现真实配置或真实格式 token。"
