package main

import (
	"bufio"
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"
)

// sseSnapshot SSE `state` 事件载荷（与 /api/machines、/api/clients 同构）。
type sseSnapshot struct {
	Machines []MachineInfo `json:"machines"`
	Clients  []ClientInfo  `json:"clients"`
	TS       int64         `json:"ts"`
}

type sseEvent struct {
	name string
	data string
}

// openSSE 建立 SSE 连接（Bearer admin token）并返回事件读取器。
func openSSE(t *testing.T, r *testRelay) *bufio.Reader {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, r.adminURL+"/api/events", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+testAdminToken)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("SSE 状态码 = %d", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); ct != "text/event-stream" {
		t.Fatalf("Content-Type = %q", ct)
	}
	return bufio.NewReader(resp.Body)
}

// readSSE 阻塞读取下一个完整事件（timeout 保护）。
func readSSE(t *testing.T, br *bufio.Reader, timeout time.Duration) sseEvent {
	t.Helper()
	type result struct {
		ev  sseEvent
		err error
	}
	ch := make(chan result, 1)
	go func() {
		var ev sseEvent
		for {
			line, err := br.ReadString('\n')
			if err != nil {
				ch <- result{err: err}
				return
			}
			line = strings.TrimRight(line, "\r\n")
			if line == "" { // 空行 = 事件终止
				ch <- result{ev: ev}
				return
			}
			if v, ok := strings.CutPrefix(line, "event: "); ok {
				ev.name = v
			}
			if v, ok := strings.CutPrefix(line, "data: "); ok {
				ev.data = v
			}
		}
	}()
	select {
	case res := <-ch:
		if res.err != nil {
			t.Fatalf("读 SSE: %v", res.err)
		}
		return res.ev
	case <-time.After(timeout):
		t.Fatal("SSE 事件超时")
		return sseEvent{}
	}
}

// waitState 读事件直到快照满足谓词（对中间帧免疫）。
func waitState(t *testing.T, br *bufio.Reader, timeout time.Duration, ok func(sseSnapshot) bool) sseSnapshot {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		remain := time.Until(deadline)
		if remain <= 0 {
			t.Fatal("等待状态快照超时")
		}
		ev := readSSE(t, br, remain)
		if ev.name != "state" {
			t.Fatalf("事件名 = %q, want state", ev.name)
		}
		var snap sseSnapshot
		if err := json.Unmarshal([]byte(ev.data), &snap); err != nil {
			t.Fatalf("data 非法: %v（%s）", err, ev.data)
		}
		if ok(snap) {
			return snap
		}
	}
}

// TestSSEClosesAfterAdminTokenRotation 已建立的 SSE 也必须在轮换后结束，
// 不能只靠建连时的鉴权持续推送机器/控制端清单。
func TestSSEClosesAfterAdminTokenRotation(t *testing.T) {
	srv, store, _ := rotateTestServer(t, nil)
	srv.sseTick.Store(int64(20 * time.Millisecond))
	ts := rotateHTTP(t, srv)

	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, ts.URL+"/api/events", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+testAdminToken)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("SSE 状态码 = %d", resp.StatusCode)
	}
	br := bufio.NewReader(resp.Body)
	if ev := readSSE(t, br, testTimeout); ev.name != "state" {
		t.Fatalf("初始事件 = %q, want state", ev.name)
	}

	newToken, err := generateAdminToken()
	if err != nil {
		t.Fatal(err)
	}
	if err := store.rotate(newToken); err != nil {
		t.Fatal(err)
	}

	closed := make(chan error, 1)
	go func() {
		for {
			if _, err := br.ReadString('\n'); err != nil {
				closed <- err
				return
			}
		}
	}()
	select {
	case <-closed:
	case <-time.After(testTimeout):
		t.Fatal("admin token 轮换后 SSE 未关闭")
	}
}

func TestSSEAuth(t *testing.T) {
	r := startRelay(t, nil)
	resp, _ := adminReq(t, r, http.MethodGet, "/api/events", "", nil, "")
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("无凭证 SSE = %d, want 401", resp.StatusCode)
	}
}

func TestSSEInitialSnapshot(t *testing.T) {
	r := startRelay(t, nil)
	br := openSSE(t, r)
	snap := waitState(t, br, testTimeout, func(sseSnapshot) bool { return true })
	if len(snap.Machines) != 0 || len(snap.Clients) != 0 {
		t.Fatalf("初始快照应为空: %+v", snap)
	}
	if snap.TS == 0 {
		t.Fatal("ts 未填")
	}
}

func TestSSELifecycleEvents(t *testing.T) {
	r := startRelay(t, nil)
	br := openSSE(t, r)
	waitState(t, br, testTimeout, func(sseSnapshot) bool { return true }) // 初始帧

	// 机器上线
	agentSess, chans := dialAgent(t, r, testMachineName, testMachineToken)
	waitState(t, br, testTimeout, func(s sseSnapshot) bool {
		return len(s.Machines) == 1 && s.Machines[0].Name == testMachineName
	})

	// 客户端上线
	clientSess := dialClient(t, r)
	waitState(t, br, testTimeout, func(s sseSnapshot) bool { return len(s.Clients) == 1 })

	// 桥接通道建立（attach 通知，快照带 channels=1）
	ch := openExec(t, clientSess, testMachineName)
	side := waitChannel(t, chans)
	waitState(t, br, testTimeout, func(s sseSnapshot) bool {
		return len(s.Clients) == 1 && s.Clients[0].Channels == 1
	})

	// 通道收尾（detach 通知，channels 归零）→ 双下线
	ch.Close()
	drainAndEcho(t, side.ch)
	waitState(t, br, testTimeout, func(s sseSnapshot) bool {
		return len(s.Clients) == 1 && s.Clients[0].Channels == 0
	})
	clientSess.Close()
	agentSess.Close()
	waitState(t, br, testTimeout, func(s sseSnapshot) bool {
		return len(s.Machines) == 0 && len(s.Clients) == 0
	})
}

// TestSSETickRefresh 无生命周期变更时周期帧仍按时到达（测试把间隔调成 100ms）。
func TestSSETickRefresh(t *testing.T) {
	r := startRelay(t, nil)
	r.srv.sseTick.Store(int64(100 * time.Millisecond))
	br := openSSE(t, r)
	waitState(t, br, testTimeout, func(sseSnapshot) bool { return true }) // 初始帧
	waitState(t, br, testTimeout, func(sseSnapshot) bool { return true }) // 周期帧
}
