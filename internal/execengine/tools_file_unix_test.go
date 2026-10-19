//go:build unix

package execengine

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

// callToolBounded 带超时调用工具：若不变量被破坏（如 open FIFO 无限阻塞），
// 测试失败而不是挂死整个包。
func callToolBounded(t *testing.T, d time.Duration, name string, args map[string]any) (any, *rpcError) {
	t.Helper()
	b, _ := json.Marshal(args)
	toolsMu.RLock()
	te := toolsReg[name]
	toolsMu.RUnlock()
	type out struct {
		res  any
		rerr *rpcError
	}
	ch := make(chan out, 1)
	go func() {
		res, rerr := te.h(&engine{}, context.Background(), b)
		ch <- out{res, rerr}
	}()
	select {
	case got := <-ch:
		return got.res, got.rerr
	case <-time.After(d):
		t.Fatalf("%s 阻塞超过 %v", name, d)
		return nil, nil
	}
}

// TestFileToolsRejectFIFO 回归：FIFO 在 open 时会阻塞到对端出现，而引擎只有
// 单个串行 worker——必须在打开前拒绝非普通文件，否则整个 exec 通道被卡死。
func TestFileToolsRejectFIFO(t *testing.T) {
	dir := t.TempDir()
	fifo := filepath.Join(dir, "pipe")
	if err := syscall.Mkfifo(fifo, 0o600); err != nil {
		t.Skipf("mkfifo 不可用: %v", err)
	}
	for _, name := range []string{"file_read", "file_write", "file_edit"} {
		_, rerr := callToolBounded(t, 2*time.Second, name, map[string]any{
			"path": fifo, "data": "", "oldText": "x", "newText": "y",
		})
		if rerr == nil || rerr.Code != -32602 {
			t.Fatalf("%s 对 FIFO 应 -32602: %v", name, rerr)
		}
	}
}

// TestOpenRegularRejectsFIFOAfterStat 覆盖 stat→open 竞态：即便路径在
// stat 时还是普通文件、open 时被换成 FIFO，open 也必须立即返回并在
// fstat 阶段拒绝，不能阻塞串行 worker。
func TestOpenRegularRejectsFIFOAfterStat(t *testing.T) {
	dir := t.TempDir()
	fifo := filepath.Join(dir, "swap")
	if err := syscall.Mkfifo(fifo, 0o600); err != nil {
		t.Skipf("mkfifo 不可用: %v", err)
	}
	done := make(chan error, 1)
	go func() {
		f, _, err := openRegularRead(fifo)
		if f != nil {
			f.Close()
			done <- nil
			return
		}
		done <- err
	}()
	select {
	case err := <-done:
		if !errors.Is(err, errNotRegular) {
			t.Fatalf("FIFO 应在 fstat 阶段被拒绝，实际: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("openRegularRead 在 FIFO 上阻塞")
	}
}

// TestFileDeleteSymlink 回归：旧实现 os.Stat 跟随链接，导致指向非空目录的
// 链接被误判为「目录非空」，悬空链接被误报不存在。Lstat 后应按链接本身删除，
// 且目标不受影响。
func TestFileDeleteSymlink(t *testing.T) {
	dir := t.TempDir()
	sub := filepath.Join(dir, "sub")
	if err := os.Mkdir(sub, 0o755); err != nil {
		t.Fatal(err)
	}
	inner := filepath.Join(sub, "x.txt")
	if err := os.WriteFile(inner, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	linkDir := filepath.Join(dir, "linkdir")
	if err := os.Symlink(sub, linkDir); err != nil {
		t.Skipf("symlink 不可用: %v", err)
	}
	mustResult(t, "file_delete", map[string]any{"path": linkDir})
	if _, err := os.Lstat(linkDir); !os.IsNotExist(err) {
		t.Fatal("指向目录的链接应已删除")
	}
	if b, err := os.ReadFile(inner); err != nil || string(b) != "keep" {
		t.Fatalf("链接目标不应受影响: %q, %v", b, err)
	}

	dangling := filepath.Join(dir, "dangling")
	if err := os.Symlink(filepath.Join(dir, "nope"), dangling); err != nil {
		t.Fatal(err)
	}
	mustResult(t, "file_delete", map[string]any{"path": dangling})
	if _, err := os.Lstat(dangling); !os.IsNotExist(err) {
		t.Fatal("悬空链接应已删除")
	}
}
