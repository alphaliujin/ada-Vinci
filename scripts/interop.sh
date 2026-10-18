#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
echo "== swift test =="
(cd AdaCore && swift test)
echo "== go interop =="
go test -tags interop ./relay -run TestSwiftInterop -v
