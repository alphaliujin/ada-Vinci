//go:build !windows

package main

import (
	"fmt"
	"os"
)

// agent-win 是 Windows GUI 程序；host.go 不带 build tag 以便任意平台运行单测，
// 因此非 Windows 构建需要显式的 main：让 `go build ./...` 通过并说明用途。
func main() {
	fmt.Fprintln(os.Stderr, "agent-win 仅支持 Windows")
	os.Exit(1)
}
