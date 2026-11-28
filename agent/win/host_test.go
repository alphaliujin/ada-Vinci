package main

import (
	"context"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/agent"
	"github.com/alpha/ada-vinci/internal/proto"
)

// fastHostOpts 测试节奏：复制生产缺省后缩短注册超时/退避，并注入拨号器。
func fastHostOpts(d agent.Dialer) agent.Options {
	opts := agent.DefaultOptions()
	opts.RegisterTimeout = 50 * time.Millisecond
	opts.KeepaliveInterval = 50 * time.Millisecond
	opts.KeepaliveTimeout = 100 * time.Millisecond
	opts.BackoffBase = 5 * time.Millisecond
	opts.BackoffMax = 20 * time.Millisecond
	opts.Dialer = d
	return opts
}

// texts 提取日志文本，便于断言。
func texts(entries []agent.LogEntry) []string {
	out := make([]string, len(entries))
	for i, e := range entries {
		out[i] = e.Text
	}
	return out
}

// failingDialer 立即失败的拨号器：不触网。
func failingDialer(context.Context, string, http.Header) (proto.Transport, error) {
	return nil, errors.New("no relay")
}

func writeHostConfig(t *testing.T, dir string) {
	t.Helper()
	data := []byte(`{"relayURL":"https://r.example.com","token":"t","name":"box"}`)
	if err := os.WriteFile(filepath.Join(dir, "agent-win.json"), data, 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestHostConfigErrorThenReload(t *testing.T) {
	dir := t.TempDir()
	opts := fastHostOpts(func(context.Context, string, http.Header) (proto.Transport, error) {
		return nil, errors.New("no relay")
	})
	h := newAgentHost(dir, "agent-win.exe", agent.Overrides{}, opts)
	h.Start()
	if snap := h.Snapshot(); snap.cfgErr == nil {
		t.Fatal("缺配置应报错")
	}
	os.WriteFile(filepath.Join(dir, "agent-win.json"),
		[]byte(`{"relayURL":"https://r.example.com","token":"t","name":"box"}`), 0o600)
	h.Restart()
	snap := h.Snapshot()
	if snap.cfgErr != nil || snap.machine != "box" {
		t.Fatalf("重载失败: %+v", snap)
	}
	if !strings.Contains(strings.Join(texts(snap.logs), "\n"), "配置:") {
		t.Fatalf("应记录配置路径: %+v", snap.logs)
	}
	h.Stop()
}

func TestHostSnapshotConcurrentWithRestart(t *testing.T) {
	dir := t.TempDir()
	writeHostConfig(t, dir)
	h := newAgentHost(dir, "agent-win.exe", agent.Overrides{}, fastHostOpts(failingDialer))
	h.Start()
	defer h.Stop()

	stop := make(chan struct{})
	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				select {
				case <-stop:
					return
				default:
					h.Snapshot()
				}
			}
		}()
	}
	for i := 0; i < 20; i++ {
		h.Restart()
	}
	close(stop)
	wg.Wait()
}

func TestHostStopTimeoutWarns(t *testing.T) {
	dir := t.TempDir()
	writeHostConfig(t, dir)
	release := make(chan struct{})
	var once sync.Once
	unblock := func() { once.Do(func() { close(release) }) }
	defer unblock()
	opts := fastHostOpts(func(context.Context, string, http.Header) (proto.Transport, error) {
		<-release
		return nil, errors.New("released")
	})
	h := newAgentHost(dir, "agent-win.exe", agent.Overrides{}, opts)
	h.Start()
	h.Stop() // 运行循环挂起，Stop 在 2s 上限后返回

	snap := h.Snapshot()
	if len(snap.logs) == 0 || snap.logs[0].Level != agent.LogWarn ||
		!strings.Contains(snap.logs[0].Text, "停止超时") {
		t.Fatalf("Stop 超时应记录 Warn 日志: %+v", snap.logs)
	}
}

func TestHostStopBounded(t *testing.T) {
	dir := t.TempDir()
	writeHostConfig(t, dir)
	release := make(chan struct{})
	var once sync.Once
	unblock := func() { once.Do(func() { close(release) }) }
	defer unblock()
	opts := fastHostOpts(func(context.Context, string, http.Header) (proto.Transport, error) {
		<-release
		return nil, errors.New("released")
	})
	h := newAgentHost(dir, "agent-win.exe", agent.Overrides{}, opts)
	h.Start()

	stopped := make(chan struct{})
	go func() {
		h.Stop()
		close(stopped)
	}()

	// Stop 等待挂起的运行循环期间不得持锁：Snapshot 必须立即返回。
	snapDone := make(chan struct{})
	go func() {
		h.Snapshot()
		close(snapDone)
	}()
	select {
	case <-snapDone:
	case <-time.After(time.Second):
		t.Fatal("Stop 等待期间持有锁，Snapshot 被阻塞")
	}

	unblock()
	select {
	case <-stopped:
	case <-time.After(3 * time.Second):
		t.Fatal("Stop 未在有界时间内返回")
	}
}
