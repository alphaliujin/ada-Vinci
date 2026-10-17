# P2 Windows/Linux Agent 实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 实现 ada Vinci 远端 agent 的 Windows 与 Linux 平台变体（共享核心 + execengine + 双平台 UI），协议零改动。

**Architecture:** 三层——`internal/execengine`（MCP over NDJSON，10 工具，仅依赖 io.ReadWriter）、`internal/agent`（配置/重连/路由/状态，共享核心）、`agent/windows`+`agent/linux`（main + UI）。agent 是 `proto.RoleAcceptor`，接收 relay 转发的 OPEN。

**Tech Stack:** Go 1.27；新增 `gopsutil/v4`、`charmbracelet/bubbletea`（v1，仅 Linux）、`golang.org/x/text`（已有间接依赖转直接）；Windows UI 手写 Win32（`golang.org/x/sys/windows`），无 cgo。

**Spec:** `docs/superpowers/specs/2026-10-17-p2-win-linux-agent-design.md`（签名与语义以其为准；本计划 Task 1 用「读 Dial 返回的 resp.StatusCode」替代 spec §8 的 RoundTripper 方案——coder/websocket v1.8.15 的 Dial 失败时已返回非 nil resp（dial.go:145），结果相同、代码更少，属于实现优化非语义变更）。

## Global Constraints

- 协议零改动：不修改 `protocol.md`、`internal/proto/` 任何导出行为（新增测试文件除外）。
- TDD：每个行为先写失败测试再实现；红→绿→重构。
- 注释与日志一律中文（仓库既有惯例）；token 永不出现在日志/错误消息。
- 单帧 payload ≤ 32 KiB 由 proto.Channel.Write 内部分帧处理，上层直接写完整数据即可。
- 全量回归门槛：`go test -race ./... && go vet ./... && gofmt -l .` 为空。
- 提交信息格式沿用仓库惯例：`feat(agent): …` / `feat(execengine): …` / `test(…)`。
- 平台注意：开发机是 darwin。Unix 侧测试直接跑；Windows 专属代码（Task 11/17）用 `//go:build windows`，交叉编译验证 + 真机测试（spec 6.3 清单）。

---

### Task 1: transport.Dial 握手状态码 typed error

**Files:**
- Modify: `internal/transport/ws.go:57-67`
- Test: `internal/transport/ws_test.go`（追加）

**Interfaces:**
- Consumes: `transport.Dial(ctx, url, DialOptions)`（P1 既有）
- Produces: `type HandshakeError struct{ Status int }`；`errors.As(err, &(*HandshakeError)(nil))` 可取 Status。后续 Task 5 用它区分 401/403。

- [ ] **Step 1: 写失败测试**

在 `ws_test.go` 追加（该文件已有 httptest 相关 import；缺的补上）：

```go
func TestDialHandshakeError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
	}))
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := transport.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http")+"/agent",
		transport.DialOptions{})
	if err == nil {
		t.Fatal("期望握手失败，得到 nil")
	}
	var he *transport.HandshakeError
	if !errors.As(err, &he) {
		t.Fatalf("期望 HandshakeError，得到 %T: %v", err, err)
	}
	if he.Status != http.StatusUnauthorized {
		t.Fatalf("期望 Status=401，得到 %d", he.Status)
	}
}
```

注：`ws_test.go` 若是 `package transport` 则去掉 `transport.` 前缀；先读文件头确认包名与既有 helper（testTimeout 等），复用之。

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/transport/ -run TestDialHandshakeError -v
```
Expected: FAIL，编译错误 `HandshakeError 未定义`。

- [ ] **Step 3: 实现**

`ws.go` 在 `Dial` 处修改（错误类型放文件顶部 var 块附近）：

```go
// HandshakeError WebSocket 握手被非 101 响应拒绝（如 token 错的 401）。
// coder/websocket 的 Dial 失败时仍返回 resp，从 StatusCode 提取。
type HandshakeError struct{ Status int }

func (e *HandshakeError) Error() string {
	return fmt.Sprintf("transport: WebSocket 握手被拒绝，HTTP %d", e.Status)
}
```

Dial 内改为：

```go
c, resp, err := websocket.Dial(ctx, url, &websocket.DialOptions{
	HTTPHeader: opts.Header,
	HTTPClient: opts.HTTPClient,
})
if err != nil {
	if resp != nil {
		return nil, &HandshakeError{Status: resp.StatusCode}
	}
	return nil, err
}
```

- [ ] **Step 4: 跑测试确认通过 + 既有全绿**

```bash
go test ./internal/transport/ -race -v
```
Expected: 新测试 PASS，既有测试全 PASS（Dial 失败路径行为只增强不改变）。

- [ ] **Step 5: Commit**

```bash
git add internal/transport/ws.go internal/transport/ws_test.go
git commit -m "feat(transport): Dial 握手失败返回带 HTTP 状态码的 HandshakeError"
```

---

### Task 2: agent 配置加载

**Files:**
- Create: `internal/agent/version.go`
- Create: `internal/agent/config.go`
- Test: `internal/agent/config_test.go`

**Interfaces:**
- Produces:
  - `var Version = "dev"`（构建时 `-X github.com/alpha/ada-vinci/internal/agent.Version=` 注入）
  - `type Config struct { RelayURL, Token, Name string }`
  - `type Overrides struct { ConfigPath, Relay, Token, Name string }`
  - `func LoadConfig(exeDir string, o Overrides) (*Config, error)`——exeDir 为 exe 所在目录（main 用 `filepath.Dir(os.Executable())` 求得后传入；测试传临时目录）
  - `func agentURL(base string) string`——base 拼 `/agent`（包内小写，Task 5 用）

- [ ] **Step 1: 写失败测试**

```go
package agent

import (
	"os"
	"path/filepath"
	"testing"
)

func writeCfg(t *testing.T, dir, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, "ada-agent.json"), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestLoadConfigFromFile(t *testing.T) {
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://relay.example.com","token":"tok","name":"win-box"}`)
	cfg, err := LoadConfig(dir, Overrides{})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RelayURL != "https://relay.example.com" || cfg.Token != "tok" || cfg.Name != "win-box" {
		t.Fatalf("cfg=%+v", cfg)
	}
}

func TestLoadConfigOverrides(t *testing.T) {
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://a.example.com","token":"file-tok"}`)
	cfg, err := LoadConfig(dir, Overrides{Relay: "https://b.example.com", Token: "flag-tok"})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RelayURL != "https://b.example.com" || cfg.Token != "flag-tok" {
		t.Fatalf("覆盖未生效: %+v", cfg)
	}
}

func TestLoadConfigMissingFileWithOverrides(t *testing.T) {
	dir := t.TempDir() // 无文件
	cfg, err := LoadConfig(dir, Overrides{Relay: "https://r.example.com", Token: "t"})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RelayURL != "https://r.example.com" {
		t.Fatalf("cfg=%+v", cfg)
	}
}

func TestLoadConfigMissingAll(t *testing.T) {
	dir := t.TempDir()
	_, err := LoadConfig(dir, Overrides{})
	if err == nil {
		t.Fatal("期望错误")
	}
	want := "未找到配置文件"
	if !strings.Contains(err.Error(), want) {
		t.Fatalf("错误应含 %q，得到 %v", want, err)
	}
}

func TestLoadConfigNameDefaultsHostname(t *testing.T) {
	dir := t.TempDir()
	writeCfg(t, dir, `{"relayURL":"https://r.example.com","token":"t"}`)
	cfg, err := LoadConfig(dir, Overrides{})
	if err != nil {
		t.Fatal(err)
	}
	h, _ := os.Hostname()
	if cfg.Name != h {
		t.Fatalf("Name=%q，期望主机名 %q", cfg.Name, h)
	}
}

func TestAgentURL(t *testing.T) {
	cases := [][2]string{
		{"https://r.example.com", "https://r.example.com/agent"},
		{"https://r.example.com/", "https://r.example.com/agent"},
		{"ws://127.0.0.1:8080", "ws://127.0.0.1:8080/agent"},
	}
	for _, c := range cases {
		if got := agentURL(c[0]); got != c[1] {
			t.Fatalf("agentURL(%q)=%q，期望 %q", c[0], got, c[1])
		}
	}
}
```

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/agent/ -v
```
Expected: FAIL，包不存在/函数未定义。

- [ ] **Step 3: 实现**

`version.go`:

```go
package agent

// Version 构建时注入（-ldflags "-X ...agent.Version=x.y.z"）。
var Version = "dev"
```

`config.go`:

```go
package agent

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Config agent 运行配置。
type Config struct {
	RelayURL string // base URL，如 https://relay.example.com
	Token    string // 设备 token
	Name     string // 机器名（注册用），缺省主机名
}

// Overrides 命令行覆盖项；非空字段覆盖配置文件同名字段。
type Overrides struct {
	ConfigPath string // -config：替代默认路径
	Relay      string // -relay
	Token      string // -token
	Name       string // -name
}

const configFileName = "ada-agent.json"

func LoadConfig(exeDir string, o Overrides) (*Config, error) {
	path := filepath.Join(exeDir, configFileName)
	if o.ConfigPath != "" {
		path = o.ConfigPath
	}
	var cfg Config
	if b, err := os.ReadFile(path); err == nil {
		if err := json.Unmarshal(b, &cfg); err != nil {
			return nil, fmt.Errorf("配置文件 %s 解析失败: %w", path, err)
		}
	} else if !os.IsNotExist(err) || o.ConfigPath != "" {
		return nil, fmt.Errorf("读取配置文件 %s 失败: %w", path, err)
	}
	if o.Relay != "" {
		cfg.RelayURL = o.Relay
	}
	if o.Token != "" {
		cfg.Token = o.Token
	}
	if o.Name != "" {
		cfg.Name = o.Name
	}
	if cfg.RelayURL == "" || cfg.Token == "" {
		return nil, fmt.Errorf("未找到配置文件 %s，且 -relay/-token 未同时提供；请在 exe 同目录创建 %s（relayURL/token/name）或用命令行参数覆盖", path, configFileName)
	}
	if cfg.Name == "" {
		h, err := os.Hostname()
		if err != nil {
			return nil, errors.New("无法确定缺省机器名，请在配置或 -name 中指定")
		}
		cfg.Name = h
	}
	return &cfg, nil
}

// agentURL base URL 拼 /agent 端点；容忍尾部斜杠。
func agentURL(base string) string {
	return strings.TrimSuffix(base, "/") + "/agent"
}
```

- [ ] **Step 4: 跑测试确认通过**

```bash
go test ./internal/agent/ -race -v
```
Expected: 全 PASS（补 `strings` import 到测试）。

- [ ] **Step 5: Commit**

```bash
git add internal/agent/
git commit -m "feat(agent): 配置加载——同目录 JSON + 命令行覆盖 + 缺省主机名"
```

---

### Task 3: 指数退避

**Files:**
- Create: `internal/agent/backoff.go`
- Test: `internal/agent/backoff_test.go`

**Interfaces:**
- Produces: `type Backoff struct{…}`；`func NewBackoff(base, max time.Duration, jitter float64, rng *rand.Rand) *Backoff`；`func (b *Backoff) Next() time.Duration`（返回本次等待时长并推进内部档位）；`func (b *Backoff) Reset()`。Task 14 用。

- [ ] **Step 1: 写失败测试**

```go
package agent

import (
	"math/rand"
	"testing"
	"time"
)

func TestBackoffSequence(t *testing.T) {
	b := NewBackoff(time.Second, 60*time.Second, 0, nil)
	want := []time.Duration{1, 2, 4, 8, 16, 32, 60, 60}
	for i, w := range want {
		if got := b.Next(); got != w*time.Second {
			t.Fatalf("第 %d 次: got %v want %v", i+1, got, w*time.Second)
		}
	}
	b.Reset()
	if got := b.Next(); got != time.Second {
		t.Fatalf("Reset 后应回 1s，got %v", got)
	}
}

func TestBackoffJitterBounded(t *testing.T) {
	b := NewBackoff(time.Second, 60*time.Second, 0.2, rand.New(rand.NewSource(42)))
	for i := 0; i < 50; i++ {
		got := b.Next()
		// 档位先取整再叠加 ±20%，档位单调递增，用宽松界验证夹逼
		if got < 800*time.Millisecond {
			t.Fatalf("低于下界: %v", got)
		}
		b.Reset() // 固定 1s 档位反复采样
		if got > 1200*time.Millisecond {
			t.Fatalf("高于上界: %v", got)
		}
	}
}
```

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/agent/ -run TestBackoff -v
```
Expected: FAIL，Backoff 未定义。

- [ ] **Step 3: 实现**

```go
package agent

import (
	"math/rand"
	"time"
)

// Backoff 指数退避：base 起、每档翻倍、封顶 max，可选 ±jitter 比例抖动。
// jitter 为 0 时序列完全确定（测试注入 0 断言精确值）。
type Backoff struct {
	base, max time.Duration
	jitter    float64
	cur       time.Duration
	rng       *rand.Rand
}

func NewBackoff(base, max time.Duration, jitter float64, rng *rand.Rand) *Backoff {
	return &Backoff{base: base, max: max, jitter: jitter, rng: rng}
}

// Next 返回本次等待时长（档位 × (1 ± jitter)），并推进档位。
func (b *Backoff) Next() time.Duration {
	if b.cur == 0 {
		b.cur = b.base
	} else if b.cur < b.max {
		b.cur *= 2
	}
	if b.cur > b.max {
		b.cur = b.max
	}
	d := b.cur
	if b.jitter > 0 && b.rng != nil {
		d += time.Duration(float64(d) * (2*b.rng.Float64() - 1) * b.jitter)
	}
	return d
}

func (b *Backoff) Reset() { b.cur = 0 }
```

- [ ] **Step 4: 跑测试确认通过**

```bash
go test ./internal/agent/ -race -run TestBackoff -v
```
Expected: PASS。

- [ ] **Step 5: Commit**

```bash
git add internal/agent/backoff.go internal/agent/backoff_test.go
git commit -m "feat(agent): 指数退避（1s→60s 封顶、±20% 抖动可注入为 0）"
```

---

### Task 4: 状态类型与非阻塞日志队列

**Files:**
- Create: `internal/agent/status.go`
- Test: `internal/agent/status_test.go`

**Interfaces:**
- Produces:
  - `type RelayState int` + `StateConnecting/StateConnected/StateReconnecting/StateStopped` + `String()`
  - `type Status struct { State RelayState; RetryIn time.Duration; AttachedCount int; FatalErr string }`
  - `type LogQueue struct{…}`；`NewLogQueue(capacity int) *LogQueue`；`Push(line string)`（满则丢最旧）；`DrainAll() []string`（取走并清空，保序）。Task 14/16/17 用。

- [ ] **Step 1: 写失败测试**

```go
package agent

import (
	"testing"
	"time"
)

func TestStateString(t *testing.T) {
	cases := map[RelayState]string{
		StateConnecting: "连接中", StateConnected: "已连接",
		StateReconnecting: "重连中", StateStopped: "已停止",
	}
	for s, w := range cases {
		if s.String() != w {
			t.Fatalf("%d.String()=%q want %q", s, s.String(), w)
		}
	}
}

func TestLogQueueOrderAndDrain(t *testing.T) {
	q := NewLogQueue(3)
	q.Push("a")
	q.Push("b")
	q.Push("c")
	got := q.DrainAll()
	if len(got) != 3 || got[0] != "a" || got[2] != "c" {
		t.Fatalf("got %v", got)
	}
	if again := q.DrainAll(); len(again) != 0 {
		t.Fatalf("排空后应无残留，got %v", again)
	}
}

func TestLogQueueDropsOldest(t *testing.T) {
	q := NewLogQueue(2)
	q.Push("a")
	q.Push("b")
	q.Push("c") // 溢出，丢 a
	got := q.DrainAll()
	if len(got) != 2 || got[0] != "b" || got[1] != "c" {
		t.Fatalf("应丢最旧，got %v", got)
	}
}

func TestStatusRetryIn(t *testing.T) {
	s := Status{State: StateReconnecting, RetryIn: 3 * time.Second, AttachedCount: 2}
	if s.AttachedCount != 2 || s.RetryIn != 3*time.Second {
		t.Fatalf("s=%+v", s)
	}
}
```

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/agent/ -run "TestState|TestLog|TestStatus" -v
```
Expected: FAIL。

- [ ] **Step 3: 实现**

```go
package agent

import (
	"sync"
	"time"
)

// RelayState 中转连接状态（UI 两状态之一）。
type RelayState int

const (
	StateConnecting RelayState = iota
	StateConnected
	StateReconnecting
	StateStopped
)

func (s RelayState) String() string {
	switch s {
	case StateConnected:
		return "已连接"
	case StateReconnecting:
		return "重连中"
	case StateStopped:
		return "已停止"
	default:
		return "连接中"
	}
}

// Status UI 快照：中转连接状态 + 重连倒计时 + 本地接入台数 + 致命错误。
type Status struct {
	State         RelayState
	RetryIn       time.Duration // StateReconnecting 时的剩余等待
	AttachedCount int
	FatalErr      string
}

// LogQueue 非阻塞日志队列：消费者慢则丢最旧，永不反压生产者。
type LogQueue struct {
	mu    sync.Mutex
	buf   []string
	capFn int
}

func NewLogQueue(capacity int) *LogQueue {
	return &LogQueue{buf: make([]string, 0, capacity), capFn: capacity}
}

func (q *LogQueue) Push(line string) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.buf) >= q.capFn {
		copy(q.buf, q.buf[1:])
		q.buf[len(q.buf)-1] = line
		return
	}
	q.buf = append(q.buf, line)
}

func (q *LogQueue) DrainAll() []string {
	q.mu.Lock()
	defer q.mu.Unlock()
	out := q.buf
	q.buf = make([]string, 0, q.capFn)
	return out
}
```

- [ ] **Step 4: 跑测试确认通过**

```bash
go test ./internal/agent/ -race -v
```
Expected: 全 PASS。

- [ ] **Step 5: Commit**

```bash
git add internal/agent/status.go internal/agent/status_test.go
git commit -m "feat(agent): UI 状态快照类型与非阻塞日志队列（满则丢最旧）"
```

---

### Task 5: Connect——拨号注册流与致命错误分类

**Files:**
- Create: `internal/agent/connect.go`
- Test: `internal/agent/connect_test.go`

**Interfaces:**
- Consumes: Task 1 `transport.HandshakeError`；Task 2 `agentURL/Version`；`proto.NewSession/SendEvent/Events/NewRegisterEvent/RegisterEvent/RegisteredEvent/ErrorEvent`、`proto.PipePair()`。
- Produces:
  - `type Dialer func(ctx context.Context, url string, header http.Header) (proto.Transport, error)`
  - `func defaultDialer(ctx, url, header)`（包 transport.Dial）
  - `type FatalError struct{ Err error }`——`IsFatal(err error) bool` 判定；`ErrVersionMismatch` 哨兵
  - `func Connect(ctx context.Context, cfg *Config, h proto.Handler, d Dialer, registerTimeout time.Duration) (*proto.Session, proto.RegisteredEvent, error)`——成功返回已完成注册握手的会话；失败返回 err（调用方据 IsFatal 决定是否重试）。Task 14 用。

- [ ] **Step 1: 写失败测试**

```go
package agent

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// fakeDialer 让 Connect 跑在内存 PipePair 上；pipeTr 是 Connect 侧拿到的一端，
// pipeSrv 是测试扮演的 relay 侧。
type fakeDialer struct {
	srv proto.Transport
	got headerRecorder
}
type headerRecorder struct{ auth string }

func (f *fakeDialer) dial(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
	f.got.auth = header.Get("Authorization")
	if url != "https://relay.example.com/agent" {
		return nil, errors.New("unexpected url " + url)
	}
	tr, srv := proto.PipePair()
	f.srv = srv
	return tr, nil
}

// srvSession 测试侧起一个 Session 收发控制事件。
func srvSession(t *testing.T, tr proto.Transport) *proto.Session {
	t.Helper()
	sess := proto.NewSession(tr, proto.RoleInitiator, nil)
	t.Cleanup(func() { sess.Close() })
	return sess
}

func TestConnectRegisterHandshake(t *testing.T) {
	f := &fakeDialer{}
	cfg := &Config{RelayURL: "https://relay.example.com", Token: "tok", Name: "win-box"}

	srvReady := make(chan *proto.Session, 1)
	go func() {
		// 等 dialer 拿到 srv 端后起服务会话
		for f.srv == nil {
			time.Sleep(time.Millisecond)
		}
		ss := srvSession(t, f.srv)
		srvReady <- ss
		var ev map[string]any
		b, err := readEvent(ss)
		if err != nil {
			t.Errorf("relay 侧读 register: %v", err)
			return
		}
		json.Unmarshal(b, &ev)
		if ev["role"] != "agent" || ev["machineName"] != "win-box" {
			t.Errorf("register 事件字段错误: %v", ev)
		}
		sendJSON(ss, proto.RegisteredEvent{Type: "registered", ProtoVersion: proto.ProtoVersion, Attached: true})
	}()

	ctx := context.Background()
	sess, reg, err := Connect(ctx, cfg, nil, f.dial, 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer sess.Close()
	if got := f.got.auth; got != "Bearer tok" {
		t.Fatalf("Authorization=%q", got)
	}
	if !reg.Attached {
		t.Fatalf("registered.Attached 应为 true: %+v", reg)
	}
}

func TestConnectVersionMismatchFatal(t *testing.T) {
	f := &fakeDialer{}
	go func() {
		for f.srv == nil {
			time.Sleep(time.Millisecond)
		}
		ss := srvSession(t, f.srv)
		b, _ := readEvent(ss)
		_ = b
		sendJSON(ss, proto.ErrorEvent{Type: "error", Code: "VERSION_MISMATCH"})
	}()
	_, _, err := Connect(context.Background(), &Config{RelayURL: "https://relay.example.com", Token: "t", Name: "n"}, nil, f.dial, 2*time.Second)
	if !errors.Is(err, ErrVersionMismatch) {
		t.Fatalf("期望 ErrVersionMismatch，得到 %v", err)
	}
	if !IsFatal(err) {
		t.Fatal("VERSION_MISMATCH 应为致命")
	}
}

func TestConnectHandshake401Fatal(t *testing.T) {
	d := func(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
		return nil, &transport.HandshakeError{Status: 401}
	}
	_, _, err := Connect(context.Background(), &Config{RelayURL: "https://r.example.com", Token: "t", Name: "n"}, nil, d, time.Second)
	var fe *FatalError
	if !errors.As(err, &fe) || !IsFatal(err) {
		t.Fatalf("期望 FatalError，得到 %v", err)
	}
	var he *transport.HandshakeError
	if !errors.As(err, &he) || he.Status != 401 {
		t.Fatalf("应保留 401 信息: %v", err)
	}
}

func TestConnectRegisterTimeoutRetryable(t *testing.T) {
	f := &fakeDialer{}
	go func() {
		for f.srv == nil {
			time.Sleep(time.Millisecond)
		}
		srvSession(t, f.srv) // 收 register 但永不回 registered
	}()
	_, _, err := Connect(context.Background(), &Config{RelayURL: "https://relay.example.com", Token: "t", Name: "n"}, nil, f.dial, 100*time.Millisecond)
	if err == nil {
		t.Fatal("期望超时错误")
	}
	if IsFatal(err) {
		t.Fatal("注册超时应可重试")
	}
}

// readEvent/sendJSON 为本文件小助手。
func readEvent(sess *proto.Session) ([]byte, error) {
	select {
	case b := <-sess.Events():
		return b, nil
	case <-sess.Done():
		return nil, errors.New("session closed")
	case <-time.After(2 * time.Second):
		return nil, errors.New("timeout")
	}
}

func sendJSON(sess *proto.Session, v any) {
	b, _ := json.Marshal(v)
	_ = sess.SendEvent(b)
}
```

注：`srvSession` 里 `t.Cleanup` 在 goroutine 中调用不合规范——改为测试主体里收集后再 Cleanup，或用 `t.Helper` + 显式注册。实现时把 goroutine 逻辑内联或封装为同步返回（推荐：dialer 内直接返回 `srv`，测试主体同步建服务会话，无需 goroutine 轮询——写测试时按此简化）。

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/agent/ -run TestConnect -v
```
Expected: FAIL，Connect 未定义。

- [ ] **Step 3: 实现**

```go
package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"runtime"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// Dialer 拨号抽象；测试注入内存管道，生产用 defaultDialer。
type Dialer func(ctx context.Context, url string, header http.Header) (proto.Transport, error)

func defaultDialer(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
	tr, err := transport.Dial(ctx, url, transport.DialOptions{Header: header})
	if err != nil {
		return nil, err
	}
	return tr, nil
}

// ErrVersionMismatch relay 明确拒绝协议版本——升级 agent 才能恢复。
var ErrVersionMismatch = errors.New("relay 拒绝：协议版本不匹配")

// FatalError 致命错误包装：重试无意义，应停止并告知用户。
type FatalError struct{ Err error }

func (e *FatalError) Error() string { return "致命错误: " + e.Err.Error() }
func (e *FatalError) Unwrap() error { return e.Err }

// IsFatal 致命（不重试）= 401/403 握手拒绝或 VERSION_MISMATCH。
func IsFatal(err error) bool {
	var fe *FatalError
	return errors.As(err, &fe)
}

// Connect 拨号并完成注册握手，返回已 registered 的会话。
// 超时/网络类错误返回裸 err（可重试）；致命错误包 FatalError。
func Connect(ctx context.Context, cfg *Config, h proto.Handler, d Dialer, registerTimeout time.Duration) (*proto.Session, proto.RegisteredEvent, error) {
	if d == nil {
		d = defaultDialer
	}
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer "+cfg.Token) // token 只进头，永不进日志
	tr, err := d(ctx, agentURL(cfg.RelayURL), hdr)
	if err != nil {
		var he *transport.HandshakeError
		if errors.As(err, &he) && (he.Status == 401 || he.Status == 403) {
			return nil, proto.RegisteredEvent{}, &FatalError{Err: fmt.Errorf("认证被拒（HTTP %d），请检查 token", he.Status)}
		}
		return nil, proto.RegisteredEvent{}, err
	}
	sess := proto.NewSession(tr, proto.RoleAcceptor, h)

	ev := proto.NewRegisterEvent("agent", cfg.Name)
	ev.Hostname, ev.OS, ev.Arch, ev.AgentVersion = mustHost(), runtime.GOOS, runtime.GOARCH, Version
	b, _ := json.Marshal(ev)
	if err := sess.SendEvent(b); err != nil {
		sess.Close()
		return nil, proto.RegisteredEvent{}, err
	}

	timeout := time.After(registerTimeout)
	for {
		select {
		case raw := <-sess.Events():
			var probe struct {
				Type string `json:"type"`
			}
			if json.Unmarshal(raw, &probe) != nil {
				sess.Close()
				return nil, proto.RegisteredEvent{}, errors.New("registered 等待期收到非法事件")
			}
			switch probe.Type {
			case "registered":
				var reg proto.RegisteredEvent
				if err := json.Unmarshal(raw, &reg); err != nil {
					sess.Close()
					return nil, proto.RegisteredEvent{}, err
				}
				return sess, reg, nil
			case "error":
				var ee proto.ErrorEvent
				json.Unmarshal(raw, &ee)
				sess.Close()
				if ee.Code == "VERSION_MISMATCH" {
					return nil, proto.RegisteredEvent{}, &FatalError{Err: ErrVersionMismatch}
				}
				return nil, proto.RegisteredEvent{}, fmt.Errorf("relay 错误事件: %s", ee.Code)
			default:
				// 其他事件（理论上不会出现）继续等
			}
		case <-sess.Done():
			return nil, proto.RegisteredEvent{}, fmt.Errorf("注册期会话终止: %w", sess.Err())
		case <-timeout:
			sess.Close()
			return nil, proto.RegisteredEvent{}, errors.New("等待 registered 超时")
		case <-ctx.Done():
			sess.Close()
			return nil, proto.RegisteredEvent{}, ctx.Err()
		}
	}
}

func mustHost() string {
	h, err := hostStub()
	if err != nil {
		return ""
	}
	return h
}
```

`mustHost` 引入 `hostStub` 便于测试注入；简化：直接 `os.Hostname()`，测试不注入（hostname 非断言点）。实现时删除 hostStub、直接用 os.Hostname，错误返回 ""。

- [ ] **Step 4: 跑测试确认通过**

```bash
go test ./internal/agent/ -race -run TestConnect -v
```
Expected: 4 个测试全 PASS。

- [ ] **Step 5: Commit**

```bash
git add internal/agent/connect.go internal/agent/connect_test.go
git commit -m "feat(agent): Connect 拨号注册流——Bearer 头、registered 等待、401/403 与 VERSION_MISMATCH 致命分类"
```

---

### Task 6: execengine 框架——NDJSON JSON-RPC + 注册表 + 串行分发

**Files:**
- Create: `internal/execengine/rpc.go`
- Create: `internal/execengine/engine.go`
- Test: `internal/execengine/engine_test.go`

**Interfaces:**
- Consumes: 无（纯 io.ReadWriter）。
- Produces:
  - `const MaxLineBytes = 64 << 20`
  - `type Options struct { MaxOutputBytes int64; ReadChunk int; Collector SysCollector }`；`func DefaultOptions() Options`（16 MiB / 16 KiB / nil=真实采集器）
  - `func Serve(ctx context.Context, rw io.ReadWriter, opts Options) error`——阻塞直到 EOF/错误/ctx 取消
  - 工具注册：`type toolHandler func(ctx context.Context, args json.RawMessage) (any, *rpcError)`；`func registerTool(name, desc string, schema json.RawMessage, h toolHandler)`（各 tools 文件 init() 调用；Task 7/8/12 用）
  - `type rpcError struct{ Code int; Message string }`（`Error() string`）；错误码常量 `ErrCodeTimeout=-32001`、`ErrCodeNotUnique=-32002`、`ErrCodeNotFound=-32003`
  - `func Tools() []string`（测试/集成用，返回注册名列表）

协议事实（实现须遵守）：MCP initialize 标准握手；tools/call 结果**直接**是 protocol.md §10.1 定义的 JSON 对象（两端都是我们的实现，契约优先于 MCP 标准格式）；响应 protocolVersion 恒 "2025-06-18"。

- [ ] **Step 1: 写失败测试**

```go
package execengine

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

// pipeServer 起 Serve 并返回客户端侧读写 + 逐行读取器。
type pipeClient struct {
	c net.Conn
	r *bufio.Reader
	t *testing.T
}

func startEngine(t *testing.T, opts Options) *pipeClient {
	t.Helper()
	c, s := net.Pipe()
	go func() { _ = Serve(context.Background(), s, opts) }()
	t.Cleanup(func() { c.Close() })
	return &pipeClient{c: c, r: bufio.NewReader(c), t: t}
}

// call 发一条请求并等一条响应（id 匹配）。
func (p *pipeClient) call(id int, method string, params any) map[string]any {
	p.t.Helper()
	b, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
	p.c.Write(append(b, '\n'))
	return p.readLine()
}

func (p *pipeClient) notify(method string, params any) {
	p.t.Helper()
	b, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "method": method, "params": params})
	p.c.Write(append(b, '\n'))
}

func (p *pipeClient) readLine() map[string]any {
	p.t.Helper()
	p.c.SetReadDeadline(time.Now().Add(5 * time.Second))
	line, err := p.r.ReadBytes('\n')
	if err != nil {
		p.t.Fatalf("读行失败: %v", err)
	}
	var m map[string]any
	if err := json.Unmarshal(line, &m); err != nil {
		p.t.Fatalf("非 JSON 行: %q", line)
	}
	return m
}

func TestInitialize(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	resp := p.call(1, "initialize", map[string]any{
		"protocolVersion": "2025-06-18",
		"clientInfo":      map[string]any{"name": "test", "version": "0"},
	})
	if resp["id"].(float64) != 1 {
		t.Fatalf("id 回显错误: %v", resp["id"])
	}
	res := resp["result"].(map[string]any)
	if res["protocolVersion"] != "2025-06-18" {
		t.Fatalf("protocolVersion: %v", res["protocolVersion"])
	}
	si := res["serverInfo"].(map[string]any)
	if si["name"] != "ada-agent" {
		t.Fatalf("serverInfo: %v", si)
	}
}

func TestPing(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	resp := p.call(2, "ping", nil)
	if _, ok := resp["result"]; !ok {
		t.Fatalf("ping 应有 result: %v", resp)
	}
}

func TestUnknownMethod(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	resp := p.call(3, "no/such", nil)
	e := resp["error"].(map[string]any)
	if e["code"].(float64) != -32601 {
		t.Fatalf("期望 -32601: %v", e)
	}
}

func TestBadJSONLineRecovers(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.c.Write([]byte("this is not json\n"))
	resp := p.readLine()
	e := resp["error"].(map[string]any)
	if e["code"].(float64) != -32700 {
		t.Fatalf("坏行应 -32700: %v", e)
	}
	// 引擎应继续工作
	ok := p.call(4, "ping", nil)
	if _, has := ok["result"]; !has {
		t.Fatalf("坏行后应恢复: %v", ok)
	}
}

func TestToolsCallUnknownTool(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.call(1, "initialize", map[string]any{"protocolVersion": "2025-06-18"})
	resp := p.call(5, "tools/call", map[string]any{"name": "nope", "arguments": map[string]any{}})
	e := resp["error"].(map[string]any)
	if e["code"].(float64) != -32602 {
		t.Fatalf("未知工具应 -32602: %v", e)
	}
}

func TestRequestsSerialized(t *testing.T) {
	p := startEngine(t, DefaultOptions())
	p.call(1, "initialize", map[string]any{"protocolVersion": "2025-06-18"})
	// 慢工具：注册临时工具（测试内注册，结束后无法反注册——测试进程隔离，可接受）
	registerTool("slow", "慢工具", []byte(`{"type":"object"}`), func(ctx context.Context, args json.RawMessage) (any, *rpcError) {
		time.Sleep(150 * time.Millisecond)
		return map[string]any{"done": true}, nil
	})
	go func() {
		p.call(2, "tools/call", map[string]any{"name": "slow"})
		p.call(3, "tools/call", map[string]any{"name": "slow"})
	}()
	first := p.readLine()
	if first["id"].(float64) != 2 {
		t.Fatalf("响应应按序: 先 id=2, got %v", first["id"])
	}
	second := p.readLine()
	if second["id"].(float64) != 3 {
		t.Fatalf("响应应按序: 后 id=3, got %v", second["id"])
	}
}

var _ = io.EOF
var _ = strings.TrimSpace
```

注：`registerTool` 的测试内注册会污染包级注册表；`slow` 名不与正式工具冲突即可。`var _` 两行仅占位避免未用 import，实现测试时按需清理。

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/execengine/ -v
```
Expected: FAIL，包不存在。

- [ ] **Step 3: 实现**

`rpc.go`:

```go
package execengine

import (
	"encoding/json"
	"fmt"
	"io"
	"sync"
)

// MaxLineBytes 单条 NDJSON 行上限（spec §4.5）。
const MaxLineBytes = 64 << 20

// JSON-RPC 与 MCP 错误码。
const (
	ErrCodeTimeout   = -32001 // exec 超时/取消，进程树已终止
	ErrCodeNotUnique = -32002 // file_edit oldText 非唯一
	ErrCodeNotFound  = -32003 // 目标不存在（文件/进程）
)

const mcpProtocolVersion = "2025-06-18"

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *rpcError) Error() string { return fmt.Sprintf("rpc %d: %s", e.Code, e.Message) }

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

func (r rpcRequest) isNotification() bool { return len(r.ID) == 0 }

type rpcResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type rpcNotification struct {
	JSONRPC string `json:"jsonrpc"`
	Method  string `json:"method"`
	Params  any    `json:"params,omitempty"`
}

// ndjsonWriter 线程安全地写 NDJSON 行（响应 worker 与 exec 流式通知并发写）。
type ndjsonWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (w *ndjsonWriter) send(v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if _, err := w.w.Write(append(b, '\n')); err != nil {
		return err
	}
	return nil
}
```

`engine.go`:

```go
package execengine

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"sync"
)

// Options execengine 行为参数（测试注入小限额/假采集器）。
type Options struct {
	MaxOutputBytes int64       // stdout+stderr 合并预算，0 = 16 MiB
	ReadChunk      int         // 流式读块，0 = 16 KiB
	Collector      SysCollector // 进程/系统工具采集器，nil = 真实实现
}

func DefaultOptions() Options { return Options{} }

func (o Options) withDefaults() Options {
	if o.MaxOutputBytes <= 0 {
		o.MaxOutputBytes = 16 << 20
	}
	if o.ReadChunk <= 0 {
		o.ReadChunk = 16 << 10
	}
	return o
}

// toolHandler / registerTool 工具注册表。各 tools_*.go 的 init() 注册。
type toolHandler func(ctx context.Context, args json.RawMessage) (any, *rpcError)

type toolEntry struct {
	desc   string
	schema json.RawMessage
	h      toolHandler
}

var (
	toolsMu    sync.RWMutex
	toolsReg   = map[string]toolEntry{}
	toolsOrder []string
)

func registerTool(name, desc string, schema json.RawMessage, h toolHandler) {
	toolsMu.Lock()
	defer toolsMu.Unlock()
	if _, dup := toolsReg[name]; !dup {
		toolsOrder = append(toolsOrder, name)
	}
	toolsReg[name] = toolEntry{desc: desc, schema: schema, h: h}
}

// Tools 已注册工具名（固定注册序）。
func Tools() []string {
	toolsMu.RLock()
	defer toolsMu.RUnlock()
	return append([]string(nil), toolsOrder...)
}

// Serve 在一条 exec 通道上运行 MCP server：读 NDJSON 请求，串行分发，
// 通知可并发写出。阻塞至 EOF/错误/ctx 取消。
func Serve(ctx context.Context, rw io.ReadWriter, opts Options) error {
	opts = opts.withDefaults()
	e := &engine{
		w:        &ndjsonWriter{w: rw},
		opts:     opts,
		inFlight: map[string]context.CancelFunc{},
	}
	reqs := make(chan rpcRequest)
	workerDone := make(chan struct{})
	go func() {
		defer close(workerDone)
		for r := range reqs {
			e.dispatch(ctx, r)
		}
	}()

	sc := bufio.NewScanner(rw)
	sc.Buffer(make([]byte, 64*1024), MaxLineBytes)
	defer close(reqs)
	for sc.Scan() {
		if ctx.Err() != nil {
			break
		}
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var r rpcRequest
		if err := json.Unmarshal(line, &r); err != nil || r.JSONRPC != "2.0" || r.Method == "" {
			e.w.send(rpcResponse{JSONRPC: "2.0", ID: json.RawMessage("null"), Error: &rpcError{Code: -32700, Message: "解析失败"}})
			continue
		}
		if r.isNotification() {
			e.handleNotification(r)
			continue
		}
		select {
		case reqs <- r:
		case <-ctx.Done():
			<-workerDone
			return ctx.Err()
		}
	}
	if err := sc.Err(); err != nil {
		e.w.send(rpcResponse{JSONRPC: "2.0", ID: json.RawMessage("null"), Error: &rpcError{Code: -32700, Message: "行超长或读取失败"}})
		<-workerDone
		return err
	}
	<-workerDone
	return ctx.Err()
}

type engine struct {
	w    *ndjsonWriter
	opts Options

	mu       sync.Mutex
	inFlight map[string]context.CancelFunc // key = 原始 id 字节串
}

func (e *engine) dispatch(ctx context.Context, r rpcRequest) {
	switch r.Method {
	case "initialize":
		e.reply(r.ID, map[string]any{
			"protocolVersion": mcpProtocolVersion,
			"capabilities":    map[string]any{"tools": map[string]any{"listChanged": false}},
			"serverInfo":      map[string]any{"name": "ada-agent", "version": agentVersion()},
		}, nil)
	case "ping":
		e.reply(r.ID, map[string]any{}, nil)
	case "tools/list":
		toolsMu.RLock()
		list := make([]map[string]any, 0, len(toolsOrder))
		for _, n := range toolsOrder {
			te := toolsReg[n]
			list = append(list, map[string]any{"name": n, "description": te.desc, "inputSchema": te.schema})
		}
		toolsMu.RUnlock()
		e.reply(r.ID, map[string]any{"tools": list}, nil)
	case "tools/call":
		e.toolCall(ctx, r)
	default:
		e.reply(r.ID, nil, &rpcError{Code: -32601, Message: "未知方法 " + r.Method})
	}
}

func (e *engine) reply(id json.RawMessage, result any, rerr *rpcError) {
	if rerr != nil {
		e.w.send(rpcResponse{JSONRPC: "2.0", ID: id, Error: rerr})
		return
	}
	e.w.send(rpcResponse{JSONRPC: "2.0", ID: id, Result: result})
}

func (e *engine) toolCall(ctx context.Context, r rpcRequest) {
	var p struct {
		Name      string          `json:"name"`
		Arguments json.RawMessage `json:"arguments"`
	}
	if err := json.Unmarshal(r.Params, &p); err != nil || p.Name == "" {
		e.reply(r.ID, nil, &rpcError{Code: -32602, Message: "tools/call 参数非法"})
		return
	}
	toolsMu.RLock()
	te, ok := toolsReg[p.Name]
	toolsMu.RUnlock()
	if !ok {
		e.reply(r.ID, nil, &rpcError{Code: -32602, Message: "未知工具 " + p.Name})
		return
	}
	cctx, cancel := context.WithCancel(ctx)
	key := string(r.ID)
	e.mu.Lock()
	e.inFlight[key] = cancel
	e.mu.Unlock()
	defer func() {
		cancel()
		e.mu.Lock()
		delete(e.inFlight, key)
		e.mu.Unlock()
	}()
	res, rerr := te.h(cctx, p.Arguments)
	e.reply(r.ID, res, rerr)
}

// handleNotification 只处理 notifications/cancelled（取消当前 in-flight 请求）。
func (e *engine) handleNotification(r rpcRequest) {
	if r.Method != "notifications/cancelled" {
		return
	}
	var p struct {
		RequestID json.RawMessage `json:"requestId"`
	}
	if json.Unmarshal(r.Params, &p) != nil {
		return
	}
	e.mu.Lock()
	cancel, ok := e.inFlight[string(p.RequestID)]
	e.mu.Unlock()
	if ok {
		cancel()
	}
}
```

`agentVersion()` 小函数放 rpc.go：`return "0.1.0"`——与 relay 注册的 AgentVersion 同源问题：agent 包有 Version 变量而 execengine 不依赖 agent（依赖方向：agent→execengine）。故 execengine 自带 `var AgentVersion = "0.1.0"`，main 里把 `agent.Version` 赋给 `execengine.AgentVersion`（一行，Task 16/17）。在 rpc.go 加：

```go
// AgentVersion serverInfo 用；main 启动时以 agent.Version 覆盖。
var AgentVersion = "0.1.0"
```

engine 里 `agentVersion()` 直接内联 `AgentVersion`。

`SysCollector` 接口本任务先建壳（Task 12 实现），否则编译不过。建 `internal/execengine/collector.go`：

```go
package execengine

// SysCollector 进程/系统信息采集抽象；真实实现 gopsutil（Task 12），测试注入假采集器。
type SysCollector interface {
	ListProcesses() ([]ProcessInfo, error)
	KillProcess(pid int) error
	SystemInfo() (SysInfo, error)
}

type ProcessInfo struct {
	PID      int     `json:"pid"`
	Name     string  `json:"name"`
	CPU      float64 `json:"cpu"`
	MemBytes int64   `json:"memBytes"`
}

type SysInfo struct {
	OS        string    `json:"os"`
	Arch      string    `json:"arch"`
	Hostname  string    `json:"hostname"`
	LoadAvg   []float64 `json:"loadAvg"` // Windows 为 null
	UptimeSec uint64    `json:"uptimeSec"`
}
```

`Options.Collectator` 字段名以 collector.go 为准（Collector）。

- [ ] **Step 4: 跑测试确认通过**

```bash
go test ./internal/execengine/ -race -v
```
Expected: 全 PASS。

- [ ] **Step 5: Commit**

```bash
git add internal/execengine/
git commit -m "feat(execengine): NDJSON JSON-RPC 框架——握手/工具注册表/串行分发/取消通知"
```

---

### Task 7: file 工具（6 个）

**Files:**
- Create: `internal/execengine/tools_file.go`
- Test: `internal/execengine/tools_file_test.go`

**Interfaces:**
- Consumes: Task 6 `registerTool/rpcError/ErrCodeNotUnique/ErrCodeNotFound`。
- Produces: 注册 `file_read/file_write/file_edit/file_list/file_stat/file_delete` 六工具。
- 平台差：`fileModeString(fs.FileMode) string`——unix 文件 `fm.String()`、windows 简化（`filemode_unix.go`/`filemode_windows.go`，build tag 拆分，本任务交付 unix 版，windows 版 Task 11 一起交）。

工具契约（照抄 protocol.md §10.1）：

```
file_read  {path, offset=0, limit=262144} → {data(base64), totalSize, eof}
file_write {path, data(base64), mode=0644} → {written}
file_edit  {path, oldText, newText} → {replaced}   oldText 必须唯一匹配
file_list  {path} → {entries:[{name,size,isDir,modTime(RFC3339)}]}
file_stat  {path} → {size,isDir,modTime(RFC3339),mode}
file_delete {path} → {deleted:true}
```

- [ ] **Step 1: 写失败测试**

```go
package execengine

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func callTool(t *testing.T, name string, args map[string]any) (map[string]any, *rpcError) {
	t.Helper()
	toolsMu.RLock()
	te, ok := toolsReg[name]
	toolsMu.RUnlock()
	if !ok {
		t.Fatalf("工具 %s 未注册", name)
	}
	b, _ := json.Marshal(args)
	res, rerr := te.h(context.Background(), b)
	if rerr != nil {
		return nil, rerr
	}
	m, _ := res.(map[string]any)
	return m, nil
}

func mustResult(t *testing.T, name string, args map[string]any) map[string]any {
	t.Helper()
	m, rerr := callTool(t, name, args)
	if rerr != nil {
		t.Fatalf("%s: %v", name, rerr)
	}
	return m
}

func TestFileWriteReadRoundtrip(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "f.txt")
	data := []byte("hello ada")
	b64 := base64.StdEncoding.EncodeToString(data)
	mustResult(t, "file_write", map[string]any{"path": path, "data": b64})
	m := mustResult(t, "file_read", map[string]any{"path": path})
	if m["data"].(string) != b64 {
		t.Fatalf("读回不一致: %v", m["data"])
	}
	if int(m["totalSize"].(float64)) != len(data) {
		t.Fatalf("totalSize: %v", m["totalSize"])
	}
	if m["eof"] != true {
		t.Fatalf("短读应 eof=true: %v", m["eof"])
	}
}

func TestFileReadPagination(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "p.bin")
	os.WriteFile(path, []byte("0123456789"), 0o644)
	m := mustResult(t, "file_read", map[string]any{"path": path, "offset": 3, "limit": 4})
	if m["data"].(string) != base64.StdEncoding.EncodeToString([]byte("3456")) {
		t.Fatalf("分页错误: %v", m["data"])
	}
	if m["eof"] != false {
		t.Fatalf("读满 limit 应 eof=false: %v", m["eof"])
	}
}

func TestFileEditUnique(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "e.txt")
	os.WriteFile(path, []byte("foo bar foo"), 0o644)
	m := mustResult(t, "file_edit", map[string]any{"path": path, "oldText": "bar", "newText": "baz"})
	if m["replaced"].(float64) != 1 {
		t.Fatalf("replaced: %v", m)
	}
	b, _ := os.ReadFile(path)
	if string(b) != "foo baz foo" {
		t.Fatalf("内容: %q", b)
	}
	_, rerr := callTool(t, "file_edit", map[string]any{"path": path, "oldText": "foo", "newText": "x"})
	if rerr == nil || rerr.Code != ErrCodeNotUnique {
		t.Fatalf("非唯一应 -32002: %v", rerr)
	}
}

func TestFileListSortedSingleLevel(t *testing.T) {
	dir := t.TempDir()
	os.Mkdir(filepath.Join(dir, "sub"), 0o755)
	os.WriteFile(filepath.Join(dir, "b.txt"), []byte("12"), 0o644)
	os.WriteFile(filepath.Join(dir, "a.txt"), []byte("1"), 0o644)
	m := mustResult(t, "file_list", map[string]any{"path": dir})
	entries := m["entries"].([]any)
	if len(entries) != 3 {
		t.Fatalf("应含 sub/a/b 三项: %v", entries)
	}
	first := entries[0].(map[string]any)
	if first["name"] != "a.txt" {
		t.Fatalf("应按名排序: %v", entries)
	}
	for _, e := range entries {
		em := e.(map[string]any)
		if em["name"] == "sub" && em["isDir"] != true {
			t.Fatalf("sub 应 isDir: %v", em)
		}
		if _, err := time.Parse(time.RFC3339, em["modTime"].(string)); err != nil {
			t.Fatalf("modTime 非 RFC3339: %v", em["modTime"])
		}
	}
}

func TestFileStat(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "s.txt")
	os.WriteFile(path, []byte("12345"), 0o644)
	m := mustResult(t, "file_stat", map[string]any{"path": path})
	if int(m["size"].(float64)) != 5 || m["isDir"] != false {
		t.Fatalf("stat: %v", m)
	}
	if m["mode"] == nil || m["mode"].(string) == "" {
		t.Fatalf("mode 应非空: %v", m)
	}
}

func TestFileDelete(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "d.txt")
	os.WriteFile(path, []byte("x"), 0o644)
	m := mustResult(t, "file_delete", map[string]any{"path": path})
	if m["deleted"] != true {
		t.Fatalf("deleted: %v", m)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("文件应已删除")
	}
	// 非空目录拒绝
	sub := filepath.Join(dir, "sub")
	os.Mkdir(sub, 0o755)
	os.WriteFile(filepath.Join(sub, "x"), []byte("x"), 0o644)
	_, rerr := callTool(t, "file_delete", map[string]any{"path": sub})
	if rerr == nil {
		t.Fatal("非空目录应报错")
	}
}

func TestFileNotFoundCode(t *testing.T) {
	_, rerr := callTool(t, "file_read", map[string]any{"path": "/definitely/not/exist"})
	if rerr == nil || rerr.Code != ErrCodeNotFound {
		t.Fatalf("缺失应 -32003: %v", rerr)
	}
}
```

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/execengine/ -run TestFile -v
```
Expected: FAIL，工具未注册。

- [ ] **Step 3: 实现**

`tools_file.go`（schema 用紧凑 JSON 字符串）：

```go
package execengine

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

func init() {
	registerTool("file_read", "读文件（分页，base64）",
		json.RawMessage(`{"type":"object","required":["path"],"properties":{"path":{"type":"string"},"offset":{"type":"integer","default":0},"limit":{"type":"integer","default":262144}}}`),
		toolFileRead)
	registerTool("file_write", "写文件（base64）",
		json.RawMessage(`{"type":"object","required":["path","data"],"properties":{"path":{"type":"string"},"data":{"type":"string"},"mode":{"type":"integer","default":420}}}`),
		toolFileWrite)
	registerTool("file_edit", "编辑文件（oldText 唯一匹配替换）",
		json.RawMessage(`{"type":"object","required":["path","oldText","newText"],"properties":{"path":{"type":"string"},"oldText":{"type":"string"},"newText":{"type":"string"}}}`),
		toolFileEdit)
	registerTool("file_list", "列目录（单层非递归）",
		json.RawMessage(`{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}`),
		toolFileList)
	registerTool("file_stat", "文件元信息",
		json.RawMessage(`{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}`),
		toolFileStat)
	registerTool("file_delete", "删除文件/空目录",
		json.RawMessage(`{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}`),
		toolFileDelete)
}

func notFound(path string) *rpcError {
	return &rpcError{Code: ErrCodeNotFound, Message: "目标不存在: " + path}
}

func toolFileRead(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path   string `json:"path"`
		Offset int64  `json:"offset"`
		Limit  int64  `json:"limit"`
	}
	json.Unmarshal(args, &p)
	if p.Path == "" {
		return nil, &rpcError{Code: -32602, Message: "path 必填"}
	}
	if p.Limit <= 0 {
		p.Limit = 262144
	}
	if p.Offset < 0 {
		return nil, &rpcError{Code: -32602, Message: "offset 不得为负"}
	}
	st, err := os.Stat(p.Path)
	if err != nil {
		return nil, notFound(p.Path)
	}
	if st.IsDir() {
		return nil, &rpcError{Code: -32602, Message: "path 是目录: " + p.Path}
	}
	f, err := os.Open(p.Path)
	if err != nil {
		return nil, notFound(p.Path)
	}
	defer f.Close()
	if _, err := f.Seek(p.Offset, 0); err != nil {
		return nil, &rpcError{Code: -32003, Message: "seek 失败: " + err.Error()}
	}
	buf := make([]byte, p.Limit)
	n, err := f.Read(buf) // 单次读；文件实现保证短读即 EOF 附近
	if err != nil && n == 0 {
		return nil, &rpcError{Code: -32003, Message: "读取失败: " + err.Error()}
	}
	return map[string]any{
		"data":      base64.StdEncoding.EncodeToString(buf[:n]),
		"totalSize": st.Size(),
		"eof":       int64(n) < p.Limit,
	}, nil
}

func toolFileWrite(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path string `json:"path"`
		Data string `json:"data"`
		Mode uint32 `json:"mode"`
	}
	json.Unmarshal(args, &p)
	if p.Path == "" || p.Data == "" {
		return nil, &rpcError{Code: -32602, Message: "path/data 必填"}
	}
	raw, err := base64.StdEncoding.DecodeString(p.Data)
	if err != nil {
		return nil, &rpcError{Code: -32602, Message: "data 非合法 base64"}
	}
	mode := fs.FileMode(0o644)
	if p.Mode != 0 {
		mode = fs.FileMode(p.Mode)
	}
	if err := os.WriteFile(p.Path, raw, mode); err != nil {
		return nil, &rpcError{Code: -32003, Message: "写入失败: " + err.Error()}
	}
	return map[string]any{"written": len(raw)}, nil
}

func toolFileEdit(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path    string `json:"path"`
		OldText string `json:"oldText"`
		NewText string `json:"newText"`
	}
	json.Unmarshal(args, &p)
	if p.Path == "" || p.OldText == "" {
		return nil, &rpcError{Code: -32602, Message: "path/oldText 必填"}
	}
	b, err := os.ReadFile(p.Path)
	if err != nil {
		return nil, notFound(p.Path)
	}
	switch n := strings.Count(string(b), p.OldText); n {
	case 0:
		return nil, notFound(p.Path + "（oldText 未出现）")
	case 1:
		nb := strings.Replace(string(b), p.OldText, p.NewText, 1)
		if err := os.WriteFile(p.Path, []byte(nb), 0o644); err != nil {
			return nil, &rpcError{Code: -32003, Message: "写回失败: " + err.Error()}
		}
		return map[string]any{"replaced": 1}, nil
	default:
		return nil, &rpcError{Code: ErrCodeNotUnique, Message: fmt.Sprintf("oldText 出现 %d 次，必须唯一", n)}
	}
}

func toolFileList(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path string `json:"path"`
	}
	json.Unmarshal(args, &p)
	if p.Path == "" {
		return nil, &rpcError{Code: -32602, Message: "path 必填"}
	}
	des, err := os.ReadDir(p.Path)
	if err != nil {
		return nil, notFound(p.Path)
	}
	sort.Slice(des, func(i, j int) bool { return des[i].Name() < des[j].Name() })
	entries := make([]map[string]any, 0, len(des))
	for _, de := range des {
		info, err := de.Info() // 符号链接不跟随：ReadDir 的 Lstat 语义
		if err != nil {
			continue
		}
		entries = append(entries, map[string]any{
			"name":    de.Name(),
			"size":    info.Size(),
			"isDir":   de.IsDir(),
			"modTime": info.ModTime().UTC().Format(time.RFC3339),
		})
	}
	return map[string]any{"entries": entries}, nil
}

func toolFileStat(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path string `json:"path"`
	}
	json.Unmarshal(args, &p)
	if p.Path == "" {
		return nil, &rpcError{Code: -32602, Message: "path 必填"}
	}
	st, err := os.Stat(p.Path)
	if err != nil {
		return nil, notFound(p.Path)
	}
	return map[string]any{
		"size":    st.Size(),
		"isDir":   st.IsDir(),
		"modTime": st.ModTime().UTC().Format(time.RFC3339),
		"mode":    fileModeString(st.Mode()),
	}, nil
}

func toolFileDelete(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		Path string `json:"path"`
	}
	json.Unmarshal(args, &p)
	if p.Path == "" {
		return nil, &rpcError{Code: -32602, Message: "path 必填"}
	}
	st, err := os.Stat(p.Path)
	if err != nil {
		return nil, notFound(p.Path)
	}
	if st.IsDir() {
		if des, _ := os.ReadDir(p.Path); len(des) > 0 {
			return nil, &rpcError{Code: -32602, Message: "目录非空，v1 不支持递归删除"}
		}
	}
	if err := os.Remove(p.Path); err != nil {
		return nil, &rpcError{Code: -32003, Message: "删除失败: " + err.Error()}
	}
	return map[string]any{"deleted": true}, nil
}

var _ = filepath.Join
```

`filemode_unix.go`（`//go:build unix`）：

```go
//go:build unix

package execengine

import "io/fs"

func fileModeString(fm fs.FileMode) string { return fm.String() }
```

- [ ] **Step 4: 跑测试确认通过**

```bash
go test ./internal/execengine/ -race -run TestFile -v
```
Expected: 全 PASS（`filepath`/`var _` 未用占位按需清理）。

- [ ] **Step 5: Commit**

```bash
git add internal/execengine/tools_file.go internal/execengine/tools_file_test.go internal/execengine/filemode_unix.go
git commit -m "feat(execengine): 六个文件工具——分页读/写/唯一编辑/列目录/元信息/非递归删除"
```

---

### Task 8: exec 核心——拼装转义 + spawn + 流式通知 + exitCode

**Files:**
- Create: `internal/execengine/exec.go`（共享：参数/预算/copyStream/exitCode 哑入口）
- Create: `internal/execengine/quote.go`（unix/windows 引号转义，纯函数跨平台可测）
- Create: `internal/execengine/exec_unix.go`（`//go:build unix`：spawn/杀树/exitCode/解码器）
- Test: `internal/execengine/exec_test.go`、`internal/execengine/quote_test.go`

**Interfaces:**
- Consumes: Task 6 `registerTool/ndjsonWriter/rpcError`。
- Produces:
  - 注册 `exec` 工具：params `{command, args[], cwd?, env{kv}?, timeoutMs?}` → 通知 `ada/stdout`/`ada/stderr` `{data:base64}` + 最终 `{exitCode, truncated}`
  - `func shellQuote(s string) string`、`func windowsQuote(s string) string`（Task 11 用）
  - `type outputBudget struct{…}`；`func newOutputBudget(n int64) *outputBudget`；`(*outputBudget).take(n int) (send int)`（返回本次可发的字节数，超限返回 0 并永久置 truncated）
  - `func (e *engine) copyStream(r io.Reader, method string)`——exec goroutine 用（读块→预算→发通知；超限继续排空但不发）
  - `func exitCodeOf(ps *os.ProcessState) int`（unix 版在此，windows 版 Task 11）
  - `func newOutputDecoder(r io.Reader) io.Reader`（unix=identity；windows=GBK，Task 11）

- [ ] **Step 1: 写转义失败测试**

`quote_test.go`:

```go
package execengine

import "testing"

func TestShellQuote(t *testing.T) {
	cases := map[string]string{
		"plain":  "plain",
		"a b":    `'a b'`,
		"it's":   `'it'\''s'`,
		"a$b":    `'a$b'`,
		"":       "''",
	}
	for in, want := range cases {
		if got := shellQuote(in); got != want {
			t.Fatalf("shellQuote(%q)=%q want %q", in, got, want)
		}
	}
}

func TestWindowsQuote(t *testing.T) {
	// MSVCRT 规则：仅含空格/制表或为空才加引号；内部 " 翻倍；尾部 \ 翻倍
	cases := map[string]string{
		"plain":   "plain",
		"a b":     `"a b"`,
		"":        `""`,
		`he said "hi"`: `"he said ""hi"""`,
		`path\`:       `"path\\"`,
	}
	for in, want := range cases {
		if got := windowsQuote(in); got != want {
			t.Fatalf("windowsQuote(%q)=%q want %q", in, got, want)
		}
	}
}
```

（map 字面量 key 带反引号/引号混排——写成合法 Go，含 `"it's"` 用双引号键。）

- [ ] **Step 2: 写 exec 行为失败测试**

`exec_test.go`（走 toolHandler 直调，net.Pipe 全链路留 Task 9/15 验证通知线格式）：

```go
package execengine

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"
)

// recordingWriter 捕获通知，供断言流式线格式。
type recordingWriter struct {
	mu    sync.Mutex
	lines []string
}

func (w *recordingWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.lines = append(w.lines, string(p))
	return len(p), nil
}

func runExec(t *testing.T, opts Options, args map[string]any) (map[string]any, *rpcError, []string) {
	t.Helper()
	rec := &recordingWriter{}
	w := &ndjsonWriter{w: rec}
	e := &engine{w: w, opts: opts.withDefaults()}
	toolsMu.RLock()
	te := toolsReg["exec"]
	toolsMu.RUnlock()
	b, _ := json.Marshal(args)
	res, rerr := te.h(context.Background(), b)
	var m map[string]any
	if res != nil {
		m, _ = res.(map[string]any)
	}
	rec.mu.Lock()
	defer rec.mu.Unlock()
	return m, rerr, append([]string(nil), rec.lines...)
}

func TestExecEcho(t *testing.T) {
	m, rerr, lines := runExec(t, DefaultOptions(), map[string]any{"command": "echo", "args": []string{"hello"}})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["exitCode"].(float64) != 0 || m["truncated"] != false {
		t.Fatalf("result: %v", m)
	}
	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, `"ada/stdout"`) {
		t.Fatalf("应有 stdout 通知: %v", lines)
	}
	// 通知参数是 base64 的 "hello\n"
	if !strings.Contains(joined, `"data":"aGVsbG8K"`) {
		t.Fatalf("stdout 数据应含 hello\\n 的 base64: %v", lines)
	}
}

func TestExecExitCode(t *testing.T) {
	m, _, _ := runExec(t, DefaultOptions(), map[string]any{"command": "sh -c 'exit 7'"})
	if m["exitCode"].(float64) != 7 {
		t.Fatalf("exitCode: %v", m)
	}
}

func TestExecSignalExit(t *testing.T) {
	// 自己杀自己：sh 收 SIGTERM → exitCode = -15
	m, _, _ := runExec(t, DefaultOptions(), map[string]any{"command": "sh -c 'kill -TERM $$'"})
	if m["exitCode"].(float64) != -15 {
		t.Fatalf("信号致死应 -signum: %v", m)
	}
}

func TestExecStderrStream(t *testing.T) {
	_, rerr, lines := runExec(t, DefaultOptions(), map[string]any{"command": "sh -c 'echo err 1>&2'"})
	if rerr != nil {
		t.Fatal(rerr)
	}
	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, `"ada/stderr"`) {
		t.Fatalf("应有 stderr 通知: %v", lines)
	}
}

func TestExecEnvOverlay(t *testing.T) {
	m, rerr, _ := runExec(t, DefaultOptions(), map[string]any{
		"command": "sh -c 'echo $ADA_TEST_VAR'",
		"env":     map[string]string{"ADA_TEST_VAR": "overlay-works"},
	})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if rerr == nil && m["exitCode"].(float64) != 0 {
		t.Fatalf("exitCode: %v", m)
	}
	// 值经通知流出（runExec 返回 lines 再查太绕——直接二次跑收 stdout）
	// 简化断言：成功退出即视为 env 生效路径无错；stdout 内容在 Task 15 集成验证。
	_ = time.Second
}

func TestExecCwd(t *testing.T) {
	dir := t.TempDir()
	m, rerr, _ := runExec(t, DefaultOptions(), map[string]any{"command": "pwd", "cwd": dir})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["exitCode"].(float64) != 0 {
		t.Fatalf("exitCode: %v", m)
	}
	// 内容断言走集成；这里验证 cwd 不存在时报参数错
	_, rerr2 := runExec(t, DefaultOptions(), map[string]any{"command": "pwd", "cwd": "/definitely/not/exist"})
	if rerr2 == nil || rerr2.Code != -32602 {
		t.Fatalf("坏 cwd 应 -32602: %v", rerr2)
	}
}

func TestExecArgsQuoting(t *testing.T) {
	// echo 一个带空格的参数：args 转义后应作为单参数
	m, rerr, lines := runExec(t, DefaultOptions(), map[string]any{
		"command": "echo", "args": []string{"a b"},
	})
	if rerr != nil {
		t.Fatal(rerr)
	}
	joined := strings.Join(lines, "\n")
	if !strings.Contains(joined, `"data":"YSBiCg=="`) { // base64("a b\n")
		t.Fatalf("args 应整体转义: %v", lines)
	}
}
```

注：`TestExecEnvOverlay` 若嫌空可改为断言通知含 base64("overlay-works\n")=`b3ZlcmxheS13b3Jrcwo=`，实现时直接做实断言，删占位 `_ = time.Second`。

- [ ] **Step 3: 跑测试确认失败**

```bash
go test ./internal/execengine/ -run "TestShell|TestWindows|TestExec" -v
```
Expected: FAIL。

- [ ] **Step 4: 实现**

`quote.go`:

```go
package execengine

import "strings"

// shellQuote POSIX sh 单引号转义：'a b' → 'a b'；含 ' 时切出引号段。
func shellQuote(s string) string {
	if s == "" {
		return "''"
	}
	if !strings.ContainsAny(s, ` |&;<>()$\"'*?[]#~=%!{},)`) {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// windowsQuote MSVCRT 命令行参数转义（Ruby 的 Windows 引用规则）：
// 需加引号条件：空、或含空格/制表；内部 " 翻倍；连续尾部 \ 翻倍。
func windowsQuote(s string) string {
	needQuotes := s == "" || strings.ContainsAny(s, " \t")
	if !needQuotes {
		return s
	}
	// 统计尾部反斜杠数
	n := 0
	for i := len(s) - 1; i >= 0 && s[i] == '\\'; i-- {
		n++
	}
	quoted := strings.ReplaceAll(s, `"`, `\"`)
	if n > 0 {
		quoted += strings.Repeat(`\`, n) // 尾部 \ 在闭引号前翻倍
	}
	return `"` + quoted + `"`
}
```

注意 `shellQuote` 第一分支的「无需引号」字符集判断保守起见可去掉（永远走单引号包裹也正确）；实现时保留简单版：非空且不含 `'` 与空白与元字符则原样，否则单引号包裹。测试用例与实现对齐为准。

`exec.go`（共享骨架）:

```go
package execengine

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"sync"
	"sync/atomic"
)

func init() {
	registerTool("exec", "执行命令（shell 语义，流式输出）",
		json.RawMessage(`{"type":"object","required":["command"],"properties":{"command":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"cwd":{"type":"string"},"env":{"type":"object"},"timeoutMs":{"type":"integer"}}}`),
		func(ctx context.Context, args json.RawMessage) (any, *rpcError) {
			return currentEngineForTest.execTool(ctx, args) // 见下方说明
		})
}
```

工具注册的 init 在包加载时发生，而 toolHandler 需要 engine 实例（opts/writer）——**修正设计**：toolHandler 签名已有 ctx + args，但 exec/file 工具需要 engine 上下文（writer、opts）。把注册表 value 改为方法型：`type toolHandler func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError)`，dispatch 调 `te.h(e, cctx, p.Arguments)`。file 工具不依赖 e 也照新签名（参数加 e 忽略）。Task 7 的 file 实现签名同步改（一行 per 函数）。Task 6 测试 `registerTool("slow", …)` 的闭包签名同步加 `e *engine` 参数。**本任务统一改为该签名并回归 Task 6/7 测试。**

`exec.go` 续：

```go
type execParams struct {
	Command   string            `json:"command"`
	Args      []string          `json:"args"`
	Cwd       string            `json:"cwd"`
	Env       map[string]string `json:"env"`
	TimeoutMs int64             `json:"timeoutMs"`
}

// outputBudget stdout+stderr 合并转发预算（spec §4.3）。
type outputBudget struct {
	mu        sync.Mutex
	remain    int64
	truncated bool
}

func newOutputBudget(n int64) *outputBudget { return &outputBudget{remain: n} }

// take 申请 n 字节；返回可发字节数（超限后返回 0 且永久 truncated）。
func (b *outputBudget) take(n int) int {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.truncated || b.remain <= 0 {
		b.truncated = true
		return 0
	}
	if int64(n) <= b.remain {
		b.remain -= int64(n)
		return n
	}
	send := int(b.remain)
	b.remain = 0
	b.truncated = true
	return send
}

func (b *outputBudget) wasTruncated() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.truncated
}

// execResult toolTool 的最终 response（protocol.md §10.1）。
type execResult struct {
	ExitCode  int  `json:"exitCode"`
	Truncated bool `json:"truncated"`
}

// copyStream 读 r 直到 EOF：预算内发通知，超限只排空。
func (e *engine) copyStream(r io.Reader, method string) {
	dec := newOutputDecoder(r)
	buf := make([]byte, e.opts.ReadChunk)
	for {
		n, err := dec.Read(buf)
		if n > 0 {
			if send := e.budget.take(n); send > 0 {
				e.w.send(rpcNotification{
					JSONRPC: "2.0", Method: method,
					Params: map[string]string{"data": base64.StdEncoding.EncodeToString(buf[:send])},
				})
			}
		}
		if err != nil {
			return
		}
	}
}
```

（`e.budget` 是 execTool 运行期字段——engine 结构体加 `budget *outputBudget`，execTool 入口赋值；两个流 goroutine 共享。）

`exec_unix.go`（`//go:build unix`）:

```go
//go:build unix

package execengine

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"syscall"
)

// newOutputDecoder unix 输出原样透传（假定 UTF-8）。
func newOutputDecoder(r interface{ Read([]byte) (int, error) }) interface{ Read([]byte) (int, error) } { return r }
```

接口绕——直接把 `newOutputDecoder` 声明为 `func newOutputDecoder(r io.Reader) io.Reader`，unix 返回 r。修正。

```go
func newOutputDecoder(r io.Reader) io.Reader { return r }

// buildCmdline 命令字符串 + 平台转义的 args 拼接。
func buildCmdline(command string, args []string) string {
	parts := make([]string, 0, len(args)+1)
	parts = append(parts, command)
	for _, a := range args {
		parts = append(parts, shellQuote(a))
	}
	return strings.Join(parts, " ")
}

func newShellCommand(line string) *exec.Cmd {
	cmd := exec.Command("/bin/sh", "-c", line)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true} // 建进程组，杀树用
	return cmd
}

// killTree 进程组整体 SIGKILL。
func killTree(pid int) {
	_ = syscall.Kill(-pid, syscall.SIGKILL)
}

// exitCodeOf 正常退出 0-255；信号致死 -signum。
func exitCodeOf(ps *os.ProcessState) int {
	if ws, ok := ps.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return -int(ws.Signal())
	}
	return ps.ExitStatus()
}
```

execTool 主体（`exec.go`，平台无关部分——spawn/pipe/超时骨架；超时完整语义 Task 9 补齐，本任务先交付无超时路径）：

```go
func (e *engine) execTool(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p execParams
	if err := json.Unmarshal(args, &p); err != nil || p.Command == "" {
		return nil, &rpcError{Code: -32602, Message: "command 必填"}
	}
	if p.Cwd != "" {
		if st, err := os.Stat(p.Cwd); err != nil || !st.IsDir() {
			return nil, &rpcError{Code: -32602, Message: "cwd 不存在或非目录: " + p.Cwd}
		}
	}
	cmd := newShellCommand(buildCmdline(p.Command, p.Args))
	cmd.Dir = p.Cwd
	cmd.Env = os.Environ()
	for k, v := range p.Env {
		cmd.Env = append(cmd.Env, k+"="+v) // 叠加：同键后者覆盖前者（exec 实现语义）
	}
	stdout, err1 := cmd.StdoutPipe()
	stderr, err2 := cmd.StderrPipe()
	if err1 != nil || err2 != nil {
		return nil, &rpcError{Code: -32003, Message: "管道创建失败"}
	}
	if err := cmd.Start(); err != nil {
		return nil, &rpcError{Code: -32003, Message: "启动失败: " + err.Error()}
	}
	e.budget = newOutputBudget(e.opts.MaxOutputBytes)
	done := make(chan struct{}, 2)
	go func() { e.copyStream(stdout, "ada/stdout"); done <- struct{}{} }()
	go func() { e.copyStream(stderr, "ada/stderr"); done <- struct{}{} }()
	<-done
	<-done
	werr := cmd.Wait()
	res := execResult{ExitCode: exitCodeOf(cmd.ProcessState), Truncated: e.budget.wasTruncated()}
	if werr != nil && res.ExitCode == 0 && cmd.ProcessState == nil {
		return nil, &rpcError{Code: -32003, Message: "等待进程失败: " + werr.Error()}
	}
	return res, nil
}
```

（Task 9 将在 Wait 前插入超时/取消计时器与错误分岔；`fmt` import 若未用则删。）

**engine 结构体变更**（engine.go）：`toolHandler` 签名改为 `func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError)`；`engine` 加字段 `budget *outputBudget`。回归 Task 6/7 测试全部通过。

- [ ] **Step 5: 跑测试确认通过（含 Task 6/7 回归）**

```bash
go test ./internal/execengine/ -race -v
```
Expected: 全 PASS。

- [ ] **Step 6: Commit**

```bash
git add internal/execengine/
git commit -m "feat(execengine): exec 核心——sh 拼装/流式通知/预算骨架/exitCode 信号映射/args 转义"
```

---

### Task 9: exec 超时杀树 + notifications/cancelled

**Files:**
- Modify: `internal/execengine/exec.go`（execTool 插入计时器）
- Test: `internal/execengine/exec_timeout_test.go`

**Interfaces:**
- Consumes: Task 8 `execTool/killTree(unix)`；Task 6 `handleNotification`（已接 inFlight cancel）。
- Produces: 超时 → 杀树 → `*rpcError{Code: ErrCodeTimeout, Message: "exec 超时（N ms），进程树已终止"}`；cancelled → 同码 `"exec 已取消，进程树已终止"`。

- [ ] **Step 1: 写失败测试**

```go
package execengine

import (
	"context"
	"encoding/json"
	"os/exec"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func TestExecTimeoutKillsTree(t *testing.T) {
	e := &engine{w: &ndjsonWriter{w: discardWriter{}}, opts: DefaultOptions().withDefaults()}
	var timedOut atomic.Bool
	// 直接调 execTool 等价路径；超时参数 150ms
	res, rerr := e.execTool(context.Background(), mustJSON(map[string]any{
		"command": "sh -c 'sleep 30 & sleep 30 & wait'", "timeoutMs": 150,
	}))
	_ = res
	if rerr == nil || rerr.Code != ErrCodeTimeout {
		t.Fatalf("期望超时错误: %v", rerr)
	}
	if !timedOut.Load() {
		_ = timedOut // 占位；真正断言在下方残留检查
	}
	// 杀树断言：1s 内不应再有 sleep 30 子进程（用 pgrep 类扫描不可移植，
	// darwin/linux 上扫 /proc 不通用——改用受控模式：命令里 sleep 用特征参数）
	time.Sleep(200 * time.Millisecond)
	out, err := exec.Command("sh", "-c", "ps -eo command | grep -c '[s]leep 30' || true").Output()
	if err == nil && strings.TrimSpace(string(out)) != "0" {
		t.Fatalf("杀树后仍有残留 sleep 30 进程: %s", out)
	}
}

func TestExecCancelledNotification(t *testing.T) {
	// net.Pipe 全链路：发起长 exec，再发 cancelled，应在远小于自然结束时收到 -32001
	c, s := netPipe()
	go func() { _ = Serve(context.Background(), s, DefaultOptions()) }()
	defer c.Close()

	writeLine(c, map[string]any{"jsonrpc": "2.0", "id": 9, "method": "initialize", "params": map[string]any{"protocolVersion": "2025-06-18"}})
	readLineOf(t, c) // initialize 响应

	writeLine(c, map[string]any{"jsonrpc": "2.0", "id": 10, "method": "tools/call",
		"params": map[string]any{"name": "exec", "arguments": map[string]any{"command": "sleep 30"}}})
	writeLine(c, map[string]any{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": map[string]any{"requestId": 10}})

	start := time.Now()
	resp := readLineOf(t, c)
	if time.Since(start) > 5*time.Second {
		t.Fatalf("取消响应过慢: %v", time.Since(start))
	}
	e := resp["error"].(map[string]any)
	if e["code"].(float64) != float64(ErrCodeTimeout) {
		t.Fatalf("取消应 -32001: %v", e)
	}
}

func mustJSON(v any) json.RawMessage {
	b, _ := json.Marshal(v)
	return b
}
```

辅助 `netPipe/writeLine/readLineOf/discardWriter` 若 Task 6 测试文件已有近似的（pipeClient），复用之；`discardWriter` 实现 `io.Writer` 丢弃。`syscall` import 若未用删除。

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/execengine/ -run "TestExecTimeout|TestExecCancelled" -v
```
Expected: FAIL——当前实现会等满 sleep 30（测试超时失败正是失败信号）。

- [ ] **Step 3: 实现**

`exec.go` 的 execTool：Start 之后、copyStream 之前插入：

```go
	var timedOut atomic.Bool
	var timer *time.Timer
	if p.TimeoutMs > 0 {
		timer = time.AfterFunc(time.Duration(p.TimeoutMs)*time.Millisecond, func() {
			timedOut.Store(true)
			cancelCtx()
			killTree(cmd.Process.Pid)
		})
	}
```

execTool 需要一个可被 cancelled 通知触发的取消通道。签名升级为方法已具备 ctx（dispatch 传 cctx，cancelled 已映射到 cancel）。用 `ctx.Done()` 感知取消：

```go
	// 观察取消（cancelled 通知 → cctx cancel）：与超时同路径杀树
	watchCancel := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			if !timedOut.Load() {
				timedOut.Store(false) // 保持 false：标记为「取消」而非「超时」
				cancelled.Store(true)
			}
			killTree(cmd.Process.Pid)
		case <-watchCancel:
		}
	}()
```

引入 `var cancelled atomic.Bool`；自然结束时 `close(watchCancel)` 防晚到取消误杀（进程已死，killTree 无害，仅状态归属）。Wait 后分岔：

```go
	<-done
	<-done
	if timer != nil {
		timer.Stop()
	}
	close(watchCancel)
	werr := cmd.Wait()
	if timedOut.Load() {
		return nil, &rpcError{Code: ErrCodeTimeout, Message: fmt.Sprintf("exec 超时（%d ms），进程树已终止", p.TimeoutMs)}
	}
	if cancelled.Load() {
		return nil, &rpcError{Code: ErrCodeTimeout, Message: "exec 已取消，进程树已终止"}
	}
	res := execResult{...} // 原逻辑
```

（cancelled 早于 timeout 判定：timer 回调先置 timedOut 再杀；watchCancel goroutine 见 ctx.Done 只在未超时时置 cancelled——两原子位互斥由检查顺序保证。）

- [ ] **Step 4: 跑测试确认通过 + 全包回归**

```bash
go test ./internal/execengine/ -race -v
```
Expected: 全 PASS（超时测试 ~350ms 内完成）。

- [ ] **Step 5: Commit**

```bash
git add internal/execengine/exec.go internal/execengine/exec_timeout_test.go
git commit -m "feat(execengine): exec 超时/取消——进程组 SIGKILL 全树终止，-32001 错误分岔"
```

---

### Task 10: 16 MiB 截断

**Files:**
- Test: `internal/execengine/exec_truncate_test.go`（实现 Task 8 已含预算，本任务验证行为并补缺）

**Interfaces:**
- Consumes: Task 8 `outputBudget`；`Options.MaxOutputBytes`。
- Produces: 行为定型——预算耗尽后通知停发、管道继续排空、进程跑完、`truncated:true`、exitCode 真实。

- [ ] **Step 1: 写失败测试**

```go
package execengine

import (
	"encoding/base64"
	"strings"
	"testing"
)

func TestExecTruncation(t *testing.T) {
	// 预算 8 字节；命令输出 200 字节后正常退出 0
	opts := Options{MaxOutputBytes: 8}
	m, rerr, lines := runExec(t, opts, map[string]any{"command": "sh -c 'printf \"abcdefghij%.0s\" {1..20}; exit 0'"})
	if rerr != nil {
		t.Fatal(rerr)
	}
	if m["truncated"] != true {
		t.Fatalf("应 truncated: %v", m)
	}
	if m["exitCode"].(float64) != 0 {
		t.Fatalf("进程应跑完: %v", m)
	}
	// 通知总量 ≤ 预算
	total := 0
	for _, l := range lines {
		if strings.Contains(l, "ada/stdout") {
			var n struct {
				Params struct {
					Data string `json:"data"`
				} `json:"params"`
			}
			decodeJSONLine(t, l, &n)
			raw, _ := base64.StdEncoding.DecodeString(n.Params.Data)
			total += len(raw)
		}
	}
	if total > 8 {
		t.Fatalf("通知超预算: %d", total)
	}
}

func TestExecCombinedStreamsBudget(t *testing.T) {
	// stdout 6 字节 + stderr 6 字节，预算 8 → 合并截断
	opts := Options{MaxOutputBytes: 8}
	m, _, _ := runExec(t, opts, map[string]any{"command": "sh -c 'printf aaaaaa; printf bbbbbb 1>&2'"})
	if m["truncated"] != true {
		t.Fatalf("合并预算应截断: %v", m)
	}
}
```

`decodeJSONLine` 用 `json.Unmarshal` 简单实现于本文件。

- [ ] **Step 2: 跑测试**

若 Task 8 的预算实现正确则直接 PASS（这是「用测试钉住行为」任务）；若 FAIL（如通知未停发、exitCode 丢失），修 `exec.go` 至绿。

```bash
go test ./internal/execengine/ -race -run TestExecTrunc -v
```

- [ ] **Step 3: Commit**

```bash
git add internal/execengine/exec_truncate_test.go internal/execengine/exec.go
git commit -m "test(execengine): 16MiB 合并预算截断行为钉死——停发通知/继续排空/真实 exitCode"
```

---

### Task 11: Windows exec——Job Object 杀树 + GBK 解码 + cmd 拼装

**Files:**
- Create: `internal/execengine/gbk.go`（无 build tag，跨平台可测）
- Create: `internal/execengine/gbk_test.go`（darwin 可跑）
- Create: `internal/execengine/exec_windows.go`（`//go:build windows`）
- Create: `internal/execengine/filemode_windows.go`（`//go:build windows`）
- Create: `internal/execengine/exec_windows_test.go`（`//go:build windows`，真机跑）
- Modify: `go.mod`（`go get golang.org/x/text`——已是间接依赖，转直接无需新下载）

**Interfaces:**
- Consumes: Task 8 `windowsQuote/outputBudget/copyStream`（copyStream 调 `newOutputDecoder`）。
- Produces（windows tag 下）: `newOutputDecoder(r io.Reader) io.Reader`（GBK→UTF-8 流式、无效字节 U+FFFD）；`buildCmdline`（windowsQuote 拼接）；`newShellCommand(line) *exec.Cmd`（`cmd /d /s /c`）；`killTree` 与 job 绑定——windows 的杀树改为**命令级**：`newShellCommand` 返回的 cmd 通过包装结构体暴露 `assignJob`；为保持 Task 8 的 `killTree(pid)` 签名，windows 实现内部维护 `pid→job 句柄` 全局映射（agent 单进程内并发 exec 数有限，map 加锁）：
  - `type jobRegistry struct{…}`；`func (j *jobRegistry) track(pid int, job windows.Handle)`；`killTree(pid)` 查表 `TerminateJobObject`。
  - `fileModeString`（windows：`dir`/`file`/`ro`）。

- [ ] **Step 1: 写 GBK 失败测试（darwin 可跑）**

```go
package execengine

import (
	"bytes"
	"io"
	"strings"
	"testing"

	"golang.org/x/text/encoding/simplifiedchinese"
)

func gbkBytes(t *testing.T, s string) []byte {
	t.Helper()
	b, err := simplifiedchinese.GBK.NewEncoder().Bytes([]byte(s))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestGBKDecoderPassThrough(t *testing.T) {
	in := gbkBytes(t, "中文测试")
	r := newGBKReader(bytes.NewReader(in))
	out, _ := io.ReadAll(r)
	if string(out) != "中文测试" {
		t.Fatalf("got %q", out)
	}
}

func TestGBKDecoderInvalidByteReplaced(t *testing.T) {
	in := append(gbkBytes(t, "前"), 0xFF, 0xFE) // 0xFF 非法 lead；0xFE 同
	in = append(in, gbkBytes(t, "后")...)
	r := newGBKReader(bytes.NewReader(in))
	out, _ := io.ReadAll(r)
	if !strings.Contains(string(out), "前") || !strings.Contains(string(out), "后") {
		t.Fatalf("前后应保留: %q", out)
	}
	if strings.Count(string(out), "�") < 2 {
		t.Fatalf("非法字节应替换 U+FFFD: %q", out)
	}
}

func TestGBKDecoderSplitAcrossChunks(t *testing.T) {
	// 一个 GBK 双字节序列被 Read 边界劈开：用小 buffer 的 reader 模拟
	in := gbkBytes(t, "中文字")
	src := &oneByteReader{r: bytes.NewReader(in)}
	r := newGBKReader(src)
	out, _ := io.ReadAll(r)
	if string(out) != "中文字" {
		t.Fatalf("劈开序列应正确续读: %q", out)
	}
}

type oneByteReader struct{ r io.Reader }

func (o *oneByteReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	return o.r.Read(p[:1])
}
```

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/execengine/ -run TestGBK -v
```
Expected: FAIL（newGBKReader 未定义——注意此测试在 darwin 跑，函数放无 tag 的 gbk.go）。

- [ ] **Step 3: 实现 gbk.go**

```go
package execengine

import (
	"io"

	"golang.org/x/text/encoding/simplifiedchinese"
	"golang.org/x/text/transform"
)

// newGBKReader GBK→UTF-8 流式解码：无效字节替换 U+FFFD，双字节序列跨
// Read 边界自动续读。算法：原始字节过 GBK transformer，遇 ErrShortSrc 且
// 块尾可能是 lead byte（≥0x81）时缓存待续；遇非法序列吐 U+FFFD 跳 1 字节。
type gbkReader struct {
	src   io.Reader
	tr    transform.Transformer
	carry []byte // 上块尾部待配对字节（至多 1）
	dst   [8192]byte
}

func newGBKReader(r io.Reader) io.Reader {
	return &gbkReader{src: r, tr: simplifiedchinese.GBK.NewDecoder().Transformer}
}

func (g *gbkReader) Read(p []byte) (int, error) {
	for len(p) > 0 {
		raw := make([]byte, 0, 4096)
		if len(g.carry) > 0 {
			raw = append(raw, g.carry...)
			g.carry = nil
		}
		buf := make([]byte, 4096-len(raw))
		n, err := g.src.Read(buf)
		raw = append(raw, buf[:n]...)
		if len(raw) == 0 {
			if err != nil {
				return 0, err
			}
			continue
		}
		for len(raw) > 0 {
			nDst, nSrc, tErr := g.tr.Transform(g.dst[:], raw, err == io.EOF)
			copy(p, g.dst[:nDst])
			p = p[nDst:]
			raw = raw[nSrc:]
			if tErr == transform.ErrShortSrc && len(raw) > 0 {
				// 块尾是待续 lead byte：留 carry 等下块
				if b := raw[len(raw)-1]; b >= 0x81 && err != io.EOF {
					g.carry = []byte{b}
					raw = raw[:len(raw)-1]
					break
				}
				// EOF 仍短：非法序列 → 吐 U+FFFD 跳 1 字节
				p = append(p, 0xEF, 0xBF, 0xBD)
				raw = raw[1:]
				continue
			}
			if tErr != nil {
				// 非法序列 → U+FFFD 跳 1 字节继续
				p = append(p, 0xEF, 0xBF, 0xBD)
				raw = raw[1:]
				continue
			}
			if nSrc == 0 && nDst == 0 {
				break
			}
		}
		if err != nil {
			return len(p0diff(p)), err // 见下方修正
		}
	}
	return totalRead, nil
}
```

上述骨架在边界情况（`p` 被直接 append 破坏调用方缓冲长度语义）上不严谨——实现时改为标准结构：内部维护 `pending []byte`（已解码未交付），Read 先冲 pending 再按需解码；对 `p` 只做 copy。以测试三用例为准（透传/非法替换/跨块续读）迭代至绿，允许重写内部实现。

- [ ] **Step 4: 跑 GBK 测试至绿**

```bash
go test ./internal/execengine/ -race -run TestGBK -v
```

- [ ] **Step 5: 写 exec_windows.go + filemode_windows.go**

```go
//go:build windows

package execengine

import (
	"context"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"strings"
	"sync"
	"unsafe"

	"golang.org/x/sys/windows"
)

func newOutputDecoder(r io.Reader) io.Reader { return newGBKReader(r) }

func buildCmdline(command string, args []string) string {
	parts := make([]string, 0, len(args)+1)
	parts = append(parts, command)
	for _, a := range args {
		parts = append(parts, windowsQuote(a))
	}
	return strings.Join(parts, " ")
}

func newShellCommand(line string) *exec.Cmd {
	return exec.Command("cmd", "/d", "/s", "/c", line)
}

func exitCodeOf(ps *os.ProcessState) int { return ps.ExitCode() }

func fileModeString(fm fs.FileMode) string {
	switch {
	case fm.IsDir():
		return "dir"
	case fm.Mode()&0o200 == 0:
		return "ro"
	default:
		return "file"
	}
}

// ---- Job Object 杀树 ----

var jobs = &jobRegistry{}

type jobRegistry struct {
	mu   sync.Mutex
	byID map[int]windows.Handle
}

func (j *jobRegistry) track(pid int, h windows.Handle) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.byID == nil {
		j.byID = map[int]windows.Handle{}
	}
	j.byID[pid] = h
}

func (j *jobRegistry) drop(pid int) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if h, ok := j.byID[pid]; ok {
		windows.CloseHandle(h)
		delete(j.byID, pid)
	}
}

func killTree(pid int) {
	jobs.mu.Lock()
	h, ok := jobs.byID[pid]
	jobs.mu.Unlock()
	if !ok {
		return
	}
	// 终止整个作业：内核保证覆盖全部后代，无 taskkill /T 的遍历竞态
	windows.TerminateJobObject(h, 1)
}

// assignJobAfterStart 把已启动（CREATE_SUSPENDED）的进程纳入 kill-on-close
// 作业后恢复其主线程。exec.Cmd 不暴露线程句柄，用快照枚举取主线程。
func assignJobAfterStart(cmd *exec.Cmd) error {
	hProc, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(cmd.Process.Pid))
	if err != nil {
		return err
	}
	defer windows.CloseHandle(hProc)

	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return err
	}
	info := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	_, err = windows.SetInformationJobObject(job,
		windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)),
		uint32(unsafe.Sizeof(info)))
	if err != nil {
		windows.CloseHandle(job)
		return err
	}
	if err := windows.AssignProcessToJobObject(job, hProc); err != nil {
		windows.CloseHandle(job)
		return err
	}
	jobs.track(cmd.Process.Pid, job)

	// 恢复主线程：快照枚举该 pid 的线程
	return resumeMainThread(cmd.Process.Pid)
}

func resumeMainThread(pid int) error {
	snap, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_THREAD, 0)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(snap)
	var te windows.ThreadEntry32
	te.Size = uint32(unsafe.Sizeof(te))
	if err := windows.Thread32First(snap, &te); err != nil {
		return err
	}
	for {
		if int(te.OwnerProcessID) == pid {
			hThread, err := windows.OpenThread(windows.THREAD_SUSPEND_RESUME, false, te.ThreadID)
			if err != nil {
				return err
			}
			defer windows.CloseHandle(hThread)
			_, err = windows.ResumeThread(hThread)
			return err
		}
		if err := windows.Thread32Next(snap, &te); err != nil {
			return err
		}
	}
}

var _ = fmt.Sprintf
```

`exec.go` 平台缝合点：windows 的 `newShellCommand` 需 CREATE_SUSPENDED + assignJob。把差异收进平台文件的 `startExec(cmd *exec.Cmd) error`：

- `exec_unix.go`：`func startExec(cmd *exec.Cmd) error { return cmd.Start() }`
- `exec_windows.go`：

```go
func startExec(cmd *exec.Cmd) error {
	cmd.SysProcAttr = &windows.SysProcAttr{CreationFlags: windows.CREATE_SUSPENDED}
	if err := cmd.Start(); err != nil {
		return err
	}
	if err := assignJobAfterStart(cmd); err != nil {
		windows.TerminateProcess(uintptr(cmd.Process.Pid)) // 失败兜底：直接杀
		cmd.Wait()
		return fmt.Errorf("作业对象分配失败: %w", err)
	}
	return nil
}
```

（`cmd.Process.Pid` 转 handle 的 TerminateProcess 用法实现时校正为 OpenProcess+TerminateProcess 标准写法。）

execTool 中 `cmd.Start()` 改调 `startExec(cmd)`；cmd.Wait() 正常返回后 windows 需 `jobs.drop(pid)`——在 execTool 收尾处调平台钩子 `afterWait(cmd)`（unix 空实现，windows drop）。

- [ ] **Step 6: 交叉编译验证（darwin 上）**

```bash
GOOS=windows GOARCH=amd64 go build ./...
GOOS=windows go vet ./internal/execengine/
```
Expected: 编译通过（windows-tagged 文件纳入编译）。

- [ ] **Step 7: 写真机测试（build tag windows，本机不跑）**

`exec_windows_test.go`：

```go
//go:build windows

package execengine

import (
	"context"
	"encoding/base64"
	"os/exec"
	"strings"
	"testing"
)

func TestExecGBKOutputWindows(t *testing.T) {
	e := &engine{w: &ndjsonWriter{w: newLineRecorder()}, opts: DefaultOptions().withDefaults()}
	res, rerr := e.execTool(context.Background(), mustJSON(map[string]any{"command": "echo 中文测试"}))
	if rerr != nil {
		t.Fatal(rerr)
	}
	if res.(map[string]any)["exitCode"].(float64) != 0 {
		t.Fatalf("res: %v", res)
	}
	joined := newLineRecorderJoined(t) // 辅助：取 recorder 内容
	if !strings.Contains(joined, base64.StdEncoding.EncodeToString([]byte("中文测试\r\n"))) {
		t.Fatalf("GBK 应转 UTF-8: %q", joined)
	}
}

func TestExecJobObjectKillsTreeWindows(t *testing.T) {
	e := &engine{w: &ndjsonWriter{w: newLineRecorder()}, opts: DefaultOptions().withDefaults()}
	_, rerr := e.execTool(context.Background(), mustJSON(map[string]any{
		"command": "start /b cmd /c ping -n 30 127.0.0.1 >nul", "timeoutMs": 500,
	}))
	if rerr == nil || rerr.Code != ErrCodeTimeout {
		t.Fatalf("期望超时: %v", rerr)
	}
	out, _ := exec.Command("tasklist", "/FI", "IMAGENAME eq PING.EXE").Output()
	if !strings.Contains(string(out), "PING.EXE") == false {
		// tasklist 无匹配时输出 "INFO: No tasks are running..."
		if strings.Contains(string(out), "PING.EXE") {
			t.Fatalf("杀树后仍有 PING.EXE 残留:\n%s", out)
		}
	}
}
```

（recorder 辅助按 exec_test.go 既有 recordingWriter 整理；断言写法实现时清理成确定逻辑：直接判 `!strings.Contains(string(out), "PING.EXE")`。）

- [ ] **Step 8: 全平台回归 + Commit**

```bash
go test ./internal/execengine/ -race -v && GOOS=windows go build ./...
git add internal/execengine/ go.mod go.sum
git commit -m "feat(execengine): Windows exec——Job Object 无竞态杀树 + GBK 流式转码 + cmd /d /s /c 拼装"
```

---

### Task 12: 进程/系统工具（collector 注入）

**Files:**
- Create: `internal/execengine/tools_sys.go`
- Create: `internal/execengine/sys_gopsutil.go`（真实采集器）
- Test: `internal/execengine/tools_sys_test.go`（假采集器）

**Interfaces:**
- Consumes: Task 6 `SysCollector/ProcessInfo/SysInfo/registerTool`。
- Produces: 注册 `process_list/process_kill/system_info`；真实采集器 `type gopsutilCollector struct{}`；`DefaultOptions()` 不变（Collector nil → dispatch 时取 `realCollector()` 包变量，测试注入假采集器通过 `Options.Collector`）。

- [ ] **Step 1: 写失败测试（假采集器）**

```go
package execengine

import (
	"context"
	"testing"
)

type fakeCollector struct {
	procs []ProcessInfo
	killed []int
	sys   SysInfo
}

func (f *fakeCollector) ListProcesses() ([]ProcessInfo, error) { return f.procs, nil }
func (f *fakeCollector) KillProcess(pid int) error {
	f.killed = append(f.killed, pid)
	return nil
}
func (f *fakeCollector) SystemInfo() (SysInfo, error) { return f.sys, nil }

func TestProcessList(t *testing.T) {
	fc := &fakeCollector{procs: []ProcessInfo{{PID: 1, Name: "init", CPU: 0.5, MemBytes: 1024}}}
	e := &engine{w: nil, opts: Options{Collector: fc}.withDefaults()}
	res, rerr := e.processList(context.Background(), nil)
	if rerr != nil {
		t.Fatal(rerr)
	}
	m := res.(map[string]any)
	list := m["processes"].([]any)
	if len(list) != 1 {
		t.Fatalf("processes: %v", list)
	}
	p := list[0].(map[string]any)
	if p["name"] != "init" || p["cpu"].(float64) != 0.5 {
		t.Fatalf("p: %v", p)
	}
}

func TestProcessKillAndNotFound(t *testing.T) {
	fc := &fakeCollector{}
	e := &engine{w: nil, opts: Options{Collector: fc}.withDefaults()}
	res, rerr := e.processKill(context.Background(), mustJSON(map[string]any{"pid": 42}))
	if rerr != nil {
		t.Fatal(rerr)
	}
	if res.(map[string]any)["killed"] != true || len(fc.killed) != 1 || fc.killed[0] != 42 {
		t.Fatalf("kill: %v %v", res, fc.killed)
	}
	// 采集器报不存在 → -32003
	fcErr := &fakeCollector{err: errNotFound} // 扩展 fake 支持错误注入
	_ = fcErr
}

func TestSystemInfoLoadAvgNilOnWindows(t *testing.T) {
	fc := &fakeCollector{sys: SysInfo{OS: "windows", Arch: "amd64", Hostname: "h", LoadAvg: nil, UptimeSec: 100}}
	e := &engine{w: nil, opts: Options{Collector: fc}.withDefaults()}
	res, _ := e.systemInfo(context.Background(), nil)
	m := res.(map[string]any)
	if m["loadAvg"] != nil {
		t.Fatalf("windows loadAvg 应为 null: %v", m["loadAvg"])
	}
}
```

（fakeCollector 的错误注入实现时补一个 `err error` 字段 + 对应分支即可；测试代码相应补断言。）

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/execengine/ -run "TestProcess|TestSystemInfo" -v
```

- [ ] **Step 3: 实现**

`tools_sys.go`:

```go
package execengine

import (
	"context"
	"encoding/json"
	"errors"
)

func init() {
	registerTool("process_list", "进程列表（pid/name/cpu%/RSS）",
		json.RawMessage(`{"type":"object","properties":{}}`),
		func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) { return e.processList(ctx, args) })
	registerTool("process_kill", "结束进程（单 PID，非树）",
		json.RawMessage(`{"type":"object","required":["pid"],"properties":{"pid":{"type":"integer"}}}`),
		func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) { return e.processKill(ctx, args) })
	registerTool("system_info", "系统信息",
		json.RawMessage(`{"type":"object","properties":{}}`),
		func(e *engine, ctx context.Context, args json.RawMessage) (any, *rpcError) { return e.systemInfo(ctx, args) })
}

var errProcNotFound = errors.New("进程不存在")

// collector 取注入或真实采集器。
func (e *engine) collector() SysCollector {
	if e.opts.Collector != nil {
		return e.opts.Collector
	}
	return realCollector
}

func (e *engine) processList(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	procs, err := e.collector().ListProcesses()
	if err != nil {
		return nil, &rpcError{Code: -32003, Message: "采集失败: " + err.Error()}
	}
	return map[string]any{"processes": procs}, nil
}

func (e *engine) processKill(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	var p struct {
		PID int `json:"pid"`
	}
	if err := json.Unmarshal(args, &p); err != nil || p.PID <= 0 {
		return nil, &rpcError{Code: -32602, Message: "pid 必填且为正"}
	}
	if err := e.collector().KillProcess(p.PID); err != nil {
		return nil, &rpcError{Code: ErrCodeNotFound, Message: err.Error()}
	}
	return map[string]any{"killed": true}, nil
}

func (e *engine) systemInfo(ctx context.Context, args json.RawMessage) (any, *rpcError) {
	si, err := e.collector().SystemInfo()
	if err != nil {
		return nil, &rpcError{Code: -32003, Message: "采集失败: " + err.Error()}
	}
	return si, nil
}
```

`sys_gopsutil.go`（先 `go get github.com/shirou/gopsutil/v4@latest`）:

```go
package execengine

import (
	"fmt"
	"runtime"

	"github.com/shirou/gopsutil/v4/host"
	"github.com/shirou/gopsutil/v4/process"
)

type gopsutilCollector struct{}

// realCollector 生产采集器；测试不替换 Options.Collector 时使用。
var realCollector SysCollector = gopsutilCollector{}

func (gopsutilCollector) ListProcesses() ([]ProcessInfo, error) {
	procs, err := process.Processes()
	if err != nil {
		return nil, err
	}
	out := make([]ProcessInfo, 0, len(procs))
	for _, p := range procs {
		name, err := p.Name()
		if err != nil || name == "" {
			continue
		}
		cpu, _ := p.Percent(0) // 瞬时百分比（非阻塞采样）
		mem, _ := p.MemoryInfo()
		var rss int64
		if mem != nil {
			rss = int64(mem.RSS)
		}
		out = append(out, ProcessInfo{PID: int(p.Pid), Name: name, CPU: cpu, MemBytes: rss})
	}
	return out, nil
}

func (gopsutilCollector) KillProcess(pid int) error {
	found, _ := process.PidExists(int32(pid))
	if !found {
		return errProcNotFound
	}
	return killProcessOS(pid)
}

func (gopsutilCollector) SystemInfo() (SysInfo, error) {
	hi, err := host.Info()
	if err != nil {
		return SysInfo{}, err
	}
	si := SysInfo{
		OS:        runtime.GOOS,
		Arch:      runtime.GOARCH,
		Hostname:  hi.Hostname,
		UptimeSec: hi.Uptime,
	}
	if runtime.GOOS != "windows" {
		la, err := host.LoadAverage()
		if err == nil {
			si.LoadAvg = []float64{la.Load1, la.Load5, la.Load15}
		}
	}
	return si, nil
}

var _ = fmt.Sprintf
```

`killProcessOS` 平台小文件：unix `syscall.Kill(pid, SIGKILL)`；windows `windows.OpenProcess(PROCESS_TERMINATE)` + `TerminateProcess`（结构同 Task 11 风格，两个 build-tag 文件）。

- [ ] **Step 4: 跑测试确认通过**

```bash
go test ./internal/execengine/ -race -v
```
Expected: 全 PASS（含真实采集器冒烟：临时加一个非注入直跑 systemInfo 的用例验证 gopsutil 在 darwin 可用）。

- [ ] **Step 5: Commit**

```bash
git add internal/execengine/ go.mod go.sum
git commit -m "feat(execengine): 进程/系统工具——gopsutil 真实采集 + 接口注入假采集器测试"
```

---

### Task 13: tcp-forward 泵（半关闭收尾）

**Files:**
- Create: `internal/agent/forward.go`
- Test: `internal/agent/forward_test.go`

**Interfaces:**
- Consumes: `proto.Session/OpenChannel/Channel（io.ReadWriteCloser + CloseReason）`。
- Produces: `func Forward(ctx context.Context, ch *proto.Channel, dialAddr string) error`——阻塞至两个方向都结束；拨号失败自行 `ch.CloseReason(proto.CloseRejected)` 返回。Task 14 路由用。

- [ ] **Step 1: 写失败测试**

```go
package agent

import (
	"context"
	"net"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

// echoServer 本地 TCP 回显服务。
func echoServer(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 4096)
				for {
					n, err := c.Read(buf)
					if n > 0 {
						c.Write(buf[:n])
					}
					if err != nil {
						return
					}
				}
			}(c)
		}
	}()
	return ln.Addr().String()
}

// channelPair 建立两条互通 Session 并打开一条通道（发起侧视角）。
func openChannelPair(t *testing.T) (client *proto.Session, ch *proto.Channel, accepted chan *proto.Channel) {
	t.Helper()
	trA, trB := proto.PipePair()
	accepted = make(chan *proto.Channel, 1)
	agentSess := proto.NewSession(trB, proto.RoleAcceptor, proto.HandlerFunc(func(c *proto.Channel, open []byte) error {
		accepted <- c
		return nil
	}))
	t.Cleanup(func() { agentSess.Close() })
	client = proto.NewSession(trA, proto.RoleInitiator, nil)
	t.Cleanup(func() { client.Close() })
	var err error
	ch, err = client.OpenChannel([]byte(`{"type":"tcp-forward","dialAddr":"127.0.0.1:1"}`))
	if err != nil {
		t.Fatal(err)
	}
	return client, ch, accepted
}

func TestForwardRoundtrip(t *testing.T) {
	addr := echoServer(t)
	_, clientCh, accepted := openChannelPair(t)
	agentCh := <-accepted

	go Forward(context.Background(), agentCh, addr)

	clientCh.Write([]byte("ping"))
	buf := make([]byte, 4)
	clientCh.SetReadDeadline? // proto.Channel 无 deadline——用 goroutine+chan 读
	done := make(chan []byte, 1)
	go func() {
		b := make([]byte, 4)
		n, _ := clientCh.Read(b)
		done <- b[:n]
	}()
	select {
	case got := <-done:
		if string(got) != "ping" {
			t.Fatalf("got %q", got)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("回显超时")
	}
}

func TestForwardDialFailRejected(t *testing.T) {
	_, clientCh, accepted := openChannelPair(t)
	agentCh := <-accepted
	go Forward(context.Background(), agentCh, "127.0.0.1:1") // 无监听，必然拒绝
	buf := make([]byte, 16)
	n, err := clientCh.Read(buf)
	if err == nil {
		t.Fatalf("应收到 CLOSE 错误，读到 %q", buf[:n])
	}
	ce, ok := err.(*proto.CloseError)
	if !ok || ce.Reason != proto.CloseRejected {
		t.Fatalf("应 CloseRejected: %v", err)
	}
}

func TestForwardHalfClose(t *testing.T) {
	// 客户端半关闭（Close）→ 泵对 TCP CloseWrite → echo 服务读到 EOF 关连接
	// → TCP→通道 EOF → 泵 Close 通道 → 客户端读到 EOF
	addr := echoServer(t)
	_, clientCh, accepted := openChannelPair(t)
	agentCh := <-accepted
	go Forward(context.Background(), agentCh, addr)

	clientCh.Write([]byte("x"))
	clientCh.Close() // 半关闭：不再写，仍可读
	eof := make(chan error, 1)
	go func() {
		buf := make([]byte, 8)
		for {
			_, err := clientCh.Read(buf)
			if err != nil {
				eof <- err
				return
			}
		}
	}()
	select {
	case err := <-eof:
		if err.Error() != "EOF" { // io.EOF
			t.Logf("读到 %v（半关闭链路各端可能报 EOF 或 CloseError(NORMAL)）", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("半关闭未传播")
	}
}
```

（测试里错误断言宽松化：EOF 或 CloseError{Reason: CloseNormal} 都算过——实现时统一为 `err == io.EOF || (&proto.CloseError{Reason: proto.CloseNormal}).Error() == err.Error()` 的结构化判断。）

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/agent/ -run TestForward -v
```

- [ ] **Step 3: 实现**

```go
package agent

import (
	"context"
	"io"
	"net"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

const dialTimeout = 10 * time.Second

type closeWriter interface{ CloseWrite() error }

// Forward 把通道桥接到 dialAddr 的 TCP 连接（spec §3.5 收尾顺序）：
// 通道→TCP 读 EOF 后 TCP CloseWrite；TCP→通道读 EOF 后 Close 通道；
// 两方向都结束才关 TCP。拨号失败自行 CLOSE(0x0003)。
func Forward(ctx context.Context, ch *proto.Channel, dialAddr string) error {
	d := net.Dialer{Timeout: dialTimeout}
	conn, err := d.DialContext(ctx, "tcp", dialAddr)
	if err != nil {
		ch.CloseReason(proto.CloseRejected)
		return err
	}
	defer conn.Close()

	var wg sync.WaitGroup
	wg.Add(2)
	go func() { // 通道 → TCP
		defer wg.Done()
		if _, err := io.Copy(conn, ch); err != nil && ctx.Err() == nil {
			// 读端错误（含 CloseError）：连接已不可用，直接关
			return
		}
		if cw, ok := conn.(closeWriter); ok {
			cw.CloseWrite() // 半关闭传播：不再发数据，但仍可收
		}
	}()
	go func() { // TCP → 通道
		defer wg.Done()
		io.Copy(ch, conn)
		ch.Close() // CloseReason(NORMAL)：本端不再写，仍可排空
	}()
	wg.Wait()
	return nil
}
```

（补 `sync` import；`ctx` 取消时上层已 kill 通道/连接，io.Copy 会以错误退出，无需额外 select。）

- [ ] **Step 4: 跑测试确认通过**

```bash
go test ./internal/agent/ -race -run TestForward -v
```

- [ ] **Step 5: Commit**

```bash
git add internal/agent/forward.go internal/agent/forward_test.go
git commit -m "feat(agent): tcp-forward 泵——双向桥接 + CLOSE 半关闭按序收尾 + 拨号失败 0x0003"
```

---

### Task 14: agent Run 核心——重连循环/心跳/在场/路由/状态

**Files:**
- Create: `internal/agent/agent.go`
- Test: `internal/agent/agent_test.go`

**Interfaces:**
- Consumes: Task 2-5、13 全部产物；`transport.Keepalive(sess, interval, timeout, onAlive)`；`execengine.Serve/Options`。
- Produces:
  - `type Options struct { RegisterTimeout, KeepaliveInterval, KeepaliveTimeout time.Duration; BackoffBase, BackoffMax time.Duration; BackoffJitter float64; Dialer Dialer; Exec execengine.Options; LogCapacity int }`
  - `func DefaultOptions() Options`（10s / 30s / 60s / 1s / 60s / 0.2 / nil / execengine.DefaultOptions() / 1000）
  - `func New(cfg *Config, opts Options) *Agent`
  - `func (a *Agent) Run(ctx context.Context) error`——阻塞；ctx 取消返回 nil；致命错误返回该错误
  - `func (a *Agent) Status() Status`；`func (a *Agent) Logs() *LogQueue`

- [ ] **Step 1: 写失败测试**

```go
package agent

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

func fastOpts(d Dialer) Options {
	o := DefaultOptions()
	o.RegisterTimeout = 500 * time.Millisecond
	o.KeepaliveInterval = 200 * time.Millisecond
	o.KeepaliveTimeout = 400 * time.Millisecond
	o.BackoffBase = 10 * time.Millisecond
	o.BackoffMax = 50 * time.Millisecond
	o.Dialer = d
	return o
}

func waitState(t *testing.T, a *Agent, want RelayState) {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		if a.Status().State == want {
			return
		}
		select {
		case <-deadline:
			t.Fatalf("等待状态 %v 超时，当前 %v", want, a.Status())
		case <-time.After(5 * time.Millisecond):
		}
	}
}

// relayStub 内存 relay：接受 agent 注册，可编程控制事件与断开。
type relayStub struct {
	sess *proto.Session
	d    *pipeDial
}

type pipeDial struct {
	srvCh chan proto.Transport
 URLs  string
}

func (p *pipeDial) dial(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
	tr, srv := proto.PipePair()
	p.srvCh <- srv
	return tr, nil
}

func newRelayStub(t *testing.T) *relayStub {
	t.Helper()
	pd := &pipeDial{srvCh: make(chan proto.Transport, 8)}
	rs := &relayStub{d: pd}
	return rs
}

func (rs *relayStub) acceptOnce(t *testing.T, reply bool) {
	t.Helper()
	srv := <-rs.d.srvCh
	ss := proto.NewSession(srv, proto.RoleInitiator, nil)
	rs.sess = ss
	go func() {
		for raw := range ss.Events() {
			var probe struct{ Type string }
			json.Unmarshal(raw, &probe)
			if probe.Type == "register" && reply {
				sendJSON(ss, proto.RegisteredEvent{Type: "registered", ProtoVersion: proto.ProtoVersion})
			}
		}
	}()
}

func TestRunConnectsAndReconnects(t *testing.T) {
	rs := newRelayStub(t)
	a := New(&Config{RelayURL: "https://r.example.com", Token: "tok", Name: "n"}, fastOpts(rs.d.dial))

	ctx, cancel := context.WithCancel(context.Background())
	runDone := make(chan error, 1)
	go func() { runDone <- a.Run(ctx) }()

	rs.acceptOnce(t, true) // 第一次：注册成功
	waitState(t, a, StateConnected)

	rs.sess.Close() // relay 侧断开
	waitState(t, a, StateReconnecting)

	rs.acceptOnce(t, true) // 第二次：重连成功
	waitState(t, a, StateConnected)

	cancel()
	if err := <-runDone; err != nil {
		t.Fatalf("ctx 取消应返回 nil: %v", err)
	}
	if a.Status().State != StateStopped {
		t.Fatalf("取消后应已停止: %v", a.Status())
	}
}

func TestRunFatalStops(t *testing.T) {
	d := func(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
		return nil, &transport.HandshakeError{Status: 401}
	}
	a := New(&Config{RelayURL: "https://r.example.com", Token: "bad", Name: "n"}, fastOpts(d))
	err := a.Run(context.Background())
	if !IsFatal(err) {
		t.Fatalf("应返回致命错误: %v", err)
	}
	if a.Status().State != StateStopped || a.Status().FatalErr == "" {
		t.Fatalf("状态应已停止且带错误: %+v", a.Status())
	}
}

func TestRunAttachDetachCount(t *testing.T) {
	rs := newRelayStub(t)
	a := New(&Config{RelayURL: "https://r.example.com", Token: "t", Name: "n"}, fastOpts(rs.d.dial))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go a.Run(ctx)

	rs.acceptOnce(t, true)
	waitState(t, a, StateConnected)

	sendJSON(rs.sess, proto.AttachEvent{Type: "attach", Client: "c1", Channels: 1})
	sendJSON(rs.sess, proto.AttachEvent{Type: "attach", Client: "c2", Channels: 1})
	waitCount(t, a, 2)
	sendJSON(rs.sess, proto.DetachEvent{Type: "detach", Client: "c1"})
	waitCount(t, a, 1)
}

func waitCount(t *testing.T, a *Agent, want int) {
	t.Helper()
	deadline := time.After(3 * time.Second)
	for a.Status().AttachedCount != want {
		select {
		case <-deadline:
			t.Fatalf("等待 count=%d 超时，当前 %d", want, a.Status().AttachedCount)
		case <-time.After(5 * time.Millisecond):
		}
	}
}

func TestAcceptRoutesExec(t *testing.T) {
	// 内存 Session 对直接验 Accept：OPEN exec → execengine 应答
	rs := newRelayStub(t)
	a := New(&Config{RelayURL: "https://r.example.com", Token: "t", Name: "n"}, fastOpts(rs.d.dial))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go a.Run(ctx)
	rs.acceptOnce(t, true)
	waitState(t, a, StateConnected)

	client := proto.NewSession(mustPipeOf(t, rs), proto.RoleInitiator, nil) // 见下
	// 更简单：直接向 agent 会话开通道——通过 relayStub 的另一端
	// 实现提示：pipeDial 需保留客户端侧 Transport。简化方案：
	// 本测试不经 pipeDial，直接手工构造 Session 对（Task 15 已覆盖全链路），
	// 这里只单测 Accept 函数：
	ch, open := openAcceptedChannel(t, a.acceptForTest())
	_ = client
	// 在 ch 上写 initialize + tools/call exec echo，读响应
	writeLineRaw(t, ch, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`)
	line := readLineRaw(t, ch)
	if !containsAll(line, `"result"`, `"ada-agent"`) {
		t.Fatalf("initialize 响应: %s", line)
	}
	_ = open
}
```

注：`TestAcceptRoutesExec` 的脚手架（`openAcceptedChannel/mustPipeOf/a.acceptForTest/writeLineRaw/readLineRaw/containsAll`）实现时基于 proto.PipePair + NewSession(RoleInitiator) + OpenChannel(`{"type":"exec"}`) + Accept handler 直调组装——这是本任务测试的核心用力点，写成确定可跑的形式（把 exec 通道两端接 net.Pipe 风格读写）。若装配繁琐，允许将该用例降级为 Task 15 集成覆盖，但 `Accept` 的路由分发（exec→Serve、tcp-forward→Forward、dialAddr 缺省→CloseRejected、未知类型→返回错误）必须有直测：

```go
func TestAcceptRoutingMatrix(t *testing.T) {
	a := New(&Config{RelayURL: "https://r", Token: "t", Name: "n"}, DefaultOptions())
	// dialAddr 缺省
	ch := openRawChannel(t, a, `{"type":"tcp-forward"}`)
	buf := make([]byte, 16)
	n, err := ch.Read(buf)
	if err == nil || !isCloseRejected(err) {
		t.Fatalf("缺 dialAddr 应 CLOSE(0x0003): %v %q", err, buf[:n])
	}
}
```

（`openRawChannel` 同上脚手架；未知类型 `{"type":"bogus"}` → ParseOpenPayload 报错 → Session 自动 CLOSE(0x0003)，断言同型。）

- [ ] **Step 2: 跑测试确认失败**

```bash
go test ./internal/agent/ -race -run "TestRun|TestAccept" -v
```

- [ ] **Step 3: 实现 agent.go**

```go
package agent

import (
	"context"
	"log"
	"sync"
	"time"

	"github.com/alpha/ada-vinci/internal/execengine"
	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// Options agent 运行参数（测试注入快节奏）。
type Options struct {
	RegisterTimeout   time.Duration
	KeepaliveInterval time.Duration
	KeepaliveTimeout  time.Duration
	BackoffBase       time.Duration
	BackoffMax        time.Duration
	BackoffJitter     float64
	Dialer            Dialer
	Exec              execengine.Options
	LogCapacity       int
}

func DefaultOptions() Options {
	return Options{
		RegisterTimeout:   10 * time.Second,
		KeepaliveInterval: 30 * time.Second,
		KeepaliveTimeout:  60 * time.Second,
		BackoffBase:       time.Second,
		BackoffMax:        60 * time.Second,
		BackoffJitter:     0.2,
		Exec:              execengine.DefaultOptions(),
		LogCapacity:       1000,
	}
}

// Agent 共享核心：重连循环 + 通道路由 + 状态/日志。
type Agent struct {
	cfg  *Config
	opts Options

	mu       sync.Mutex
	state    RelayState
	retryIn  time.Duration
	clients  map[string]bool
	attached bool
	fatalErr string

	logs *LogQueue
}

func New(cfg *Config, opts Options) *Agent {
	if opts.LogCapacity <= 0 {
		opts.LogCapacity = 1000
	}
	return &Agent{cfg: cfg, opts: opts, clients: map[string]bool{}, logs: NewLogQueue(opts.LogCapacity)}
}

func (a *Agent) Logs() *LogQueue { return a.logs }

func (a *Agent) Status() Status {
	a.mu.Lock()
	defer a.mu.Unlock()
	st := Status{State: a.state, RetryIn: a.retryIn, FatalErr: a.fatalErr}
	st.AttachedCount = len(a.clients)
	if st.AttachedCount == 0 && a.attached {
		st.AttachedCount = 1 // registered.attached=true 但尚未见 attach 事件
	}
	return st
}

func (a *Agent) setState(s RelayState) {
	a.mu.Lock()
	if a.state != s {
		a.state = s
		a.mu.Unlock()
		a.logs.Push("状态: " + s.String())
		return
	}
	a.mu.Unlock()
}

func (a *Agent) setRetryIn(d time.Duration) {
	a.mu.Lock()
	a.retryIn = d
	a.mu.Unlock()
}

// Run 阻塞运行至 ctx 取消（返回 nil）或致命错误（返回该错误）。
func (a *Agent) Run(ctx context.Context) error {
	bo := NewBackoff(a.opts.BackoffBase, a.opts.BackoffMax, a.opts.BackoffJitter, nil)
	for {
		a.setState(StateConnecting)
		sessCtx, sessCancel := context.WithCancel(ctx)
		handler := proto.HandlerFunc(func(ch *proto.Channel, open []byte) error {
			return a.route(sessCtx, ch, open)
		})
		sess, reg, err := Connect(sessCtx, a.cfg, handler, a.opts.Dialer, a.opts.RegisterTimeout)
		if err != nil {
			sessCancel()
			if IsFatal(err) {
				a.markStopped(err)
				return err
			}
			if ctx.Err() != nil {
				return nil
			}
			if !a.backoffWait(ctx, bo) {
				return nil
			}
			continue
		}

		// 注册成功：重置退避、进入已连接、记录初始 attached
		bo.Reset()
		a.setState(StateConnected)
		a.mu.Lock()
		a.attached = reg.Attached
		a.mu.Unlock()
		a.logs.Push("已连接 relay，机器名 " + a.cfg.Name)

		go a.eventLoop(sessCtx, sess)
		go func() {
			if err := transport.Keepalive(sess, a.opts.KeepaliveInterval, a.opts.KeepaliveTimeout, nil); err != nil {
				sess.Close() // 心跳失败：关会话触发重连
			}
		}()

		select {
		case <-sess.Done():
			sessCancel()
			if ctx.Err() != nil {
				return nil
			}
			a.logs.Push("会话断开: " + errString(sess.Err()))
			if !a.backoffWait(ctx, bo) {
				return nil
			}
		case <-ctx.Done():
			sess.Close()
			sessCancel()
			a.setState(StateStopped)
			return nil
		}
	}
}

// backoffWait 重连等待；每 100ms 刷新 RetryIn 快照。返回 false 表示 ctx 取消。
func (a *Agent) backoffWait(ctx context.Context, bo *Backoff) bool {
	a.setState(StateReconnecting)
	d := bo.Next()
	deadline := time.NewTimer(d)
	defer deadline.Stop()
	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	start := time.Now()
	for {
		a.setRetryIn(d - time.Since(start))
		select {
		case <-deadline.C:
			return true
		case <-ctx.Done():
			a.setState(StateStopped)
			return false
		case <-tick.C:
		}
	}
}

func (a *Agent) markStopped(err error) {
	a.mu.Lock()
	a.fatalErr = err.Error()
	a.mu.Unlock()
	a.setState(StateStopped)
}

// eventLoop 消费 channel 0 事件（attach/detach 维护客户端集合）。
func (a *Agent) eventLoop(ctx context.Context, sess *proto.Session) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-sess.Done():
			a.mu.Lock()
			a.clients = map[string]bool{}
			a.mu.Unlock()
			return
		case raw := <-sess.Events():
			a.handleEvent(raw)
		}
	}
}

func (a *Agent) handleEvent(raw []byte) {
	var probe struct{ Type string }
	if jsonUnmarshal(raw, &probe) != nil {
		return
	}
	switch probe.Type {
	case "attach":
		var ev proto.AttachEvent
		if jsonUnmarshal(raw, &ev) == nil && ev.Client != "" {
			a.mu.Lock()
			a.clients[ev.Client] = true
			a.mu.Unlock()
			a.logs.Push("客户端接入: " + ev.Client)
		}
	case "detach":
		var ev proto.DetachEvent
		if jsonUnmarshal(raw, &ev) == nil {
			a.mu.Lock()
			delete(a.clients, ev.Client)
			a.mu.Unlock()
			a.logs.Push("客户端断开: " + ev.Client)
		}
	}
}

// route OPEN 分流（spec §3.5）。
func (a *Agent) route(ctx context.Context, ch *proto.Channel, open []byte) error {
	p, err := proto.ParseOpenPayload(open)
	if err != nil {
		return err // Session 自动 CLOSE(0x0003)
	}
	switch p.Type {
	case proto.ChannelTypeExec:
		go func() { _ = execengine.Serve(ctx, ch, a.opts.Exec) }()
		return nil
	case proto.ChannelTypeTCPForward:
		if p.DialAddr == "" {
			ch.CloseReason(proto.CloseRejected)
			return nil // 「同侧端口」语义只能由客户端填，缺省拒绝
		}
		addr := p.DialAddr
		go func() { _ = Forward(ctx, ch, addr) }()
		return nil
	}
	return errUnknownChannel
}

var errUnknownChannel = log.Printf and error — 实现为 errors.New("agent: 未知通道类型")
```

`jsonUnmarshal/errString` 为薄封装（直接 encoding/json + err != nil ? err.Error() : "EOF"）；`log` import 不需要——日志全走 a.logs。`errUnknownChannel` 用 `errors.New`。注意 `Connect` 的 sessCtx 传递：注册等待也应随会话终止退出，Connect 内部已监听 sess.Done。

- [ ] **Step 4: 跑测试确认通过**

```bash
go test ./internal/agent/ -race -v
```
Expected: 全 PASS。

- [ ] **Step 5: Commit**

```bash
git add internal/agent/agent.go internal/agent/agent_test.go
git commit -m "feat(agent): Run 核心——退避重连/心跳/attach-detach 计数/OPEN 路由/状态机"
```

---

### Task 15: relay 回环集成测试

**Files:**
- Create: `relay/agent_integration_test.go`

**Interfaces:**
- Consumes: Task 14 `agent.New/Run/Status`；P1 harness（`startRelay/dialClient/dialAgent` 同文件既有 helper）；`execengine.Tools()`。
- Produces: 端到端验证（无新生产代码；此任务是 P2 的全链路验收测试）。

- [ ] **Step 1: 写测试**

```go
package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"net"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/agent"
)

// agentHarness 起 真 relay + 真 agent（走 ws://127.0.0.1）。
func agentHarness(t *testing.T) *agent.Agent {
	t.Helper()
	r := startRelay(t, nil)
	cfg := &agent.Config{RelayURL: r.wsURL, Token: testMachineToken, Name: testMachineName}
	opts := agent.DefaultOptions()
	opts.RegisterTimeout = 2 * time.Second
	a := agent.New(cfg, opts)
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	go func() { _ = a.Run(ctx) }()
	waitAgentState(t, a, agent.StateConnected)
	return a
}

func waitAgentState(t *testing.T, a *agent.Agent, want agent.RelayState) {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for a.Status().State != want {
		select {
		case <-deadline:
			t.Fatalf("等 agent %v 超时，当前 %+v", want, a.Status())
		case <-time.After(10 * time.Millisecond):
		}
	}
}

// openExecChannel client 侧开 exec 通道并做 MCP 握手。
func openExecChannel(t *testing.T, r *testRelay) net.Conn {
	t.Helper()
	// dialClient 起的 Session 上 OpenChannel 后，通道即 io.ReadWriteCloser——
	// 但 harness 的 Session 在测试内；这里直接返回 *proto.Channel 包装。
	return nil // 见实现说明
}

func TestIntegrationExecRoundtrip(t *testing.T) {
	r := startRelay(t, nil)
	cfg := &agent.Config{RelayURL: r.wsURL, Token: testMachineToken, Name: testMachineName}
	a := agent.New(cfg, agent.DefaultOptions())
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	go func() { _ = a.Run(ctx) }()
	waitAgentState(t, a, agent.StateConnected)

	client := dialClient(t, r)
	ch, err := client.OpenChannel([]byte(`{"type":"exec","target":"` + testMachineName + `"}`))
	if err != nil {
		t.Fatal(err)
	}

	w := bufio.NewWriter(ch)
	respCh := make(chan map[string]any, 4)
	go func() {
		r := bufio.NewReader(ch)
		for {
			line, err := r.ReadBytes('\n')
			if err != nil {
				return
			}
			var m map[string]any
			json.Unmarshal(line, &m)
			respCh <- m
		}
	}()

	sendMCP := func(id int, method string, params any) {
		b, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
		w.Write(append(b, '\n'))
		w.Flush()
	}

	sendMCP(1, "initialize", map[string]any{"protocolVersion": "2025-06-18"})
	// 收 initialize 响应 + （exec 完成前的）stdout 通知 + 最终响应
	deadline := time.After(5 * time.Second)
	var lastResp map[string]any
	gotStdout := ""
loop:
	for {
		select {
		case m := <-respCh:
			if m["id"] == nil { // 通知
				if m["method"] == "ada/stdout" {
					d, _ := base64.StdEncoding.DecodeString(m["params"].(map[string]any)["data"].(string))
					gotStdout += string(d)
				}
				continue
			}
			if m["id"].(float64) == 1 && m["result"] != nil && m["result"].(map[string]any)["serverInfo"] != nil {
				continue // initialize 响应
			}
			lastResp = m
			break loop
		case <-deadline:
			t.Fatal("集成链路超时")
		}
	}
	sendMCP(2, "tools/call", map[string]any{"name": "exec", "arguments": map[string]any{"command": "echo", "args": []string{"integration-hello"}}})
	for {
		select {
		case m := <-respCh:
			if m["id"] == nil {
				if m["method"] == "ada/stdout" {
					d, _ := base64.StdEncoding.DecodeString(m["params"].(map[string]any)["data"].(string))
					gotStdout += string(d)
				}
				continue
			}
			lastResp = m
			if lastResp["id"].(float64) == 2 {
				res := lastResp["result"].(map[string]any)
				if res["exitCode"].(float64) != 0 {
					t.Fatalf("exitCode: %v", res)
				}
				if gotStdout != "integration-hello\n" {
					t.Fatalf("stdout: %q", gotStdout)
				}
				return
			}
		case <-deadline:
			t.Fatal("exec 超时")
		}
	}
}

func TestIntegrationFileRoundtripAndDetach(t *testing.T) {
	r := startRelay(t, nil)
	cfg := &agent.Config{RelayURL: r.wsURL, Token: testMachineToken, Name: testMachineName}
	a := agent.New(cfg, agent.DefaultOptions())
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	go func() { _ = a.Run(ctx) }()
	waitAgentState(t, a, agent.StateConnected)

	client := dialClient(t, r)
	// 先开一条通道让 attach 发生
	ch, err := client.OpenChannel([]byte(`{"type":"exec","target":"` + testMachineName + `"}`))
	if err != nil {
		t.Fatal(err)
	}
	waitAgentCount(t, a, 1)

	ch.Close() // 最后一条通道关闭 → detach
	waitAgentCount(t, a, 0)
}

func waitAgentCount(t *testing.T, a *agent.Agent, want int) {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		s := a.Status()
		if s.AttachedCount == want {
			return
		}
		select {
		case <-deadline:
			t.Fatalf("等 count=%d 超时: %+v", want, s)
		case <-time.After(10 * time.Millisecond):
		}
	}
}
```

（`openExecChannel` 模板与未用 import 实现时清理；`TestIntegrationExecRoundtrip` 是主用例——真 relay 桥接 + 真 agent 路由 + 真 execengine 执行 + 流式回传。）

- [ ] **Step 2: 跑测试确认通过（此类测试预期首次即绿——前序任务已各自 TDD；失败则回溯修）**

```bash
go test ./relay/ -race -run TestIntegration -v -timeout 60s
```
Expected: 2 个集成测试 PASS。

- [ ] **Step 3: 全仓回归**

```bash
go test -race ./... && go vet ./... && gofmt -l .
```
Expected: 全绿、无输出。

- [ ] **Step 4: Commit**

```bash
git add relay/agent_integration_test.go
git commit -m "test(relay): agent 全链路集成——注册/桥接 exec 流式回传/attach-detach 计数"
```

---

### Task 16: Linux TUI main

**Files:**
- Create: `agent/linux/main.go`
- Modify: `go.mod`（`go get github.com/charmbracelet/bubbletea@v1`）

**Interfaces:**
- Consumes: Task 2/14 全部；`execengine.AgentVersion`。
- Produces: `agent/linux` 可执行（`go build ./agent/linux`）；无测试（UI 层，真机验收覆盖——darwain 上仅 `GOOS=linux go build` 编译验证）。

- [ ] **Step 1: 实现 main.go**

```go
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"

	"github.com/alpha/ada-vinci/internal/agent"
	"github.com/alpha/ada-vinci/internal/execengine"
)

type tickMsg time.Time
type snapshotMsg struct {
	status agent.Status
	logs   []string
}

type model struct {
	status agent.Status
	logs   []string
	maxLog int
	err    string // 配置错误（不启动 agent）
	agent  *agent.Agent
	cancel context.CancelFunc
}

func (m model) Init() tea.Cmd { return tea.Tick(250*time.Millisecond, func(t time.Time) tea.Msg { return tickMsg(t) }) }

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tickMsg:
		if m.agent != nil {
			st := m.agent.Status()
			logs := m.agent.Logs().DrainAll()
			m.status = st
			if len(logs) > 0 {
				m.logs = append(m.logs, logs...)
				if overflow := len(m.logs) - m.maxLog; overflow > 0 {
					m.logs = m.logs[overflow:]
				}
			}
		}
		return m, tea.Tick(250*time.Millisecond, func(t time.Time) tea.Msg { return tickMsg(t) })
	case tea.KeyMsg:
		switch msg.String() {
		case "q", "ctrl+c":
			return m, tea.Quit
		}
	}
	return m, nil
}

func (m model) View() string {
	var b strings.Builder
	if m.err != "" {
		b.WriteString("配置错误: " + m.err + "\n按 q 退出\n")
		return b.String()
	}
	b.WriteString("中转连接: " + m.status.State.String())
	if m.status.State == agent.StateReconnecting {
		b.WriteString(fmt.Sprintf("（%ds 后重试）", int(m.status.RetryIn.Seconds())+1))
	}
	if m.status.FatalErr != "" {
		b.WriteString("  错误: " + m.status.FatalErr)
	}
	b.WriteString("\n")
	b.WriteString(fmt.Sprintf("本地接入: %d 台客户端\n", m.status.AttachedCount))
	b.WriteString(strings.Repeat("─", 40) + "\n")
	for _, l := range m.logs {
		b.WriteString(l + "\n")
	}
	return b.String()
}

func main() {
	var o agent.Overrides
	flag.StringVar(&o.ConfigPath, "config", "", "配置文件路径（默认 exe 同目录 ada-agent.json）")
	flag.StringVar(&o.Relay, "relay", "", "relay base URL 覆盖")
	flag.StringVar(&o.Token, "token", "", "token 覆盖")
	flag.StringVar(&o.Name, "name", "", "机器名覆盖")
	flag.Parse()

	exe, _ := os.Executable()
	dir := filepath.Dir(exe)
	cfg, cfgErr := agent.LoadConfig(dir, o)

	execengine.AgentVersion = agent.Version

	m := model{maxLog: 1000, err: ""}
	if cfgErr != nil {
		m.err = cfgErr.Error()
	} else {
		ctx, cancel := context.WithCancel(context.Background())
		m.agent = agent.New(cfg, agent.DefaultOptions())
		m.cancel = cancel
		go func() { _ = m.agent.Run(ctx) }()
	}

	p := tea.NewProgram(m)
	if _, err := p.Run(); err != nil {
		fmt.Fprintln(os.Stderr, "TUI 运行失败:", err)
		os.Exit(1)
	}
	if m.cancel != nil {
		m.cancel()
		time.Sleep(300 * time.Millisecond) // 给优雅关停留时间（会话 Close 很快）
	}
}
```

（bubbletea v1 的 `p.Run()` 返回最终 model——退出后从返回值取 cancel 调用；实现按 v1 API 校正：`finalModel, err := p.Run()`、`m = finalModel.(model)`。）

- [ ] **Step 2: 编译验证（darwin 上交叉编译）**

```bash
go get github.com/charmbracelet/bubbletea@v1
GOOS=linux GOARCH=amd64 go build ./agent/linux
go build ./... # 确认主平台不受影响
```
Expected: 两个 build 通过。

- [ ] **Step 3: Commit**

```bash
git add agent/linux/main.go go.mod go.sum
git commit -m "feat(agent/linux): Bubble Tea TUI——两状态行+日志尾窗+倒计时+q 退出"
```

---

### Task 17: Windows Win32 UI main

**Files:**
- Create: `agent/windows/main.go`（`//go:build windows`）
- Create: `agent/windows/ui_windows.go`（窗口/消息循环/控件，`//go:build windows`）

**Interfaces:**
- Consumes: Task 2/14；Task 11 windows API 风格（`golang.org/x/sys/windows` 已在依赖树）。
- Produces: Windows exe（`-ldflags -H=windowsgui`）；无 darwin 测试，交叉编译验证 + 真机验收。

- [ ] **Step 1: 实现 ui_windows.go（核心骨架）**

```go
//go:build windows

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32   = windows.NewLazySystemDLL("user32.dll")
	gdi32    = windows.NewLazySystemDLL("gdi32.dll")

	pRegisterClassExW   = user32.NewProc("RegisterClassExW")
	pCreateWindowExW    = user32.NewProc("CreateWindowExW")
	pDefWindowProcW     = user32.NewProc("DefWindowProcW")
	pGetMessageW        = user32.NewProc("GetMessageW")
	pTranslateMessage   = user32.NewProc("TranslateMessage")
	pDispatchMessageW   = user32.NewProc("DispatchMessageW")
	pPostQuitMessage    = user32.NewProc("PostQuitMessage")
	pSetTimer           = user32.NewProc("SetTimer")
	pKillTimer          = user32.NewProc("KillTimer")
	pSetWindowTextW     = user32.NewProc("SetWindowTextW")
	pSendMessageW       = user32.NewProc("SendMessageW")
	pGetStockObject     = gdi32.NewProc("GetStockObject")
	pSetProcessDpiAwarenessContext = user32.NewProc("SetProcessDpiAwarenessContext")
)

const (
	WM_DESTROY = 0x0002
	WM_TIMER   = 0x0113
	WM_APP     = 0x8000

	WS_OVERLAPPEDWINDOW = 0x00CF0000
	WS_VISIBLE          = 0x10000000

	ES_READONLY   = 0x0800
	ES_MULTILINE  = 0x0004
	ES_AUTOVSCROLL = 0x0080
	WS_VSCROLL    = 0x00200000
	WS_CHILD      = 0x40000000

	DEFAULT_GUI_FONT = 17

	EM_SETSEL    = 0x00B1
	EM_REPLACESEL = 0x00C2

	timerID = 1
)

type wndClassExW struct {
	Size, Style                 uint32
	WndProc                     uintptr
	ClsExtra, WndExtra          int32
	Instance, Icon, Cursor, Bg  windows.Handle
	MenuName, ClassName         *uint16
	IconSm                      windows.Handle
}

type point struct{ X, Y int32 }
type msg struct {
	Hwnd    windows.HWND
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      point
}

// appUI 持控件句柄与 agent 引用（跨 goroutine 只经 WM_TIMER 在 UI 线程触碰）。
type appUI struct {
	hwndStatus, hwndAttached, hwndLog windows.HWND
	onTimer                           func()
}

func (u *appUI) wndProc(hwnd windows.HWND, msg uint32, wp, lp uintptr) uintptr {
	switch msg {
	case WM_TIMER:
		if wp == timerID && u.onTimer != nil {
			u.onTimer()
		}
		return 0
	case WM_DESTROY:
		pPostQuitMessage.Call(0)
		return 0
	}
	r, _, _ := pDefWindowProcW.Call(uintptr(hwnd), uintptr(msg), wp, lp)
	return r
}

func toUTF16(s string) *uint16 { return windows.StringToUTF16Ptr(s) }

func (u *appUI) setStatus(relay, attached string) {
	pSetWindowTextW.Call(uintptr(u.hwndStatus), uintptr(unsafe.Pointer(toUTF16(relay))))
	pSetWindowTextW.Call(uintptr(u.hwndAttached), uintptr(unsafe.Pointer(toUTF16(attached))))
}

// appendLog 只读 EDIT 追加一行并滚动到底（EM_SETSEL 到末尾 + EM_REPLACESEL）。
func (u *appUI) appendLog(lines []string) {
	for _, l := range lines {
		pSendMessageW.Call(uintptr(u.hwndLog), EM_SETSEL, ^uintptr(0), ^uintptr(0)) // 选区移到末尾
		pSendMessageW.Call(uintptr(u.hwndLog), EM_REPLACESEL, 0,
			uintptr(unsafe.Pointer(toUTF16(l+"\r\n"))))
	}
}

// runUI 创建窗口与消息循环，阻塞至关窗。onTimer 在 UI 线程周期回调。
func runUI(onTimer func()) error {
	pSetProcessDpiAwarenessContext.Call(uintptr(^uintptr(3))) // SYSTEM_AWARE = -3 的 DPI_AWARENESS_CONTEXT

	hInst := windows.GetModuleHandle(nil)
	ui := &appUI{onTimer: onTimer}

	className := toUTF16("AdaAgentWnd")
	wc := wndClassExW{
		Size: uint32(unsafe.Sizeof(wndClassExW{})),
		WndProc: windows.NewCallback(ui.wndProc),
		Instance: windows.Handle(hInst),
		Bg: windows.Handle(pGetStockObject.Call(DEFAULT_GUI_FONT)[0] + 1), // COLOR_WINDOW+1 背景刷；实现时改用 GetSysColorBrush
		ClassName: className,
	}
	_, _, err := pRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))
	if err != nil && err != syscall.Errno(0) {
		return err
	}

	hwnd := windows.HWND(pCreateWindowExW.Call(0,
		uintptr(unsafe.Pointer(className)),
		uintptr(unsafe.Pointer(toUTF16("ada agent"))),
		WS_OVERLAPPEDWINDOW|WS_VISIBLE,
		64, 64, 720, 480,
		0, 0, uintptr(hInst), 0)[0])

	createChild := func(class, text string, style uintptr, x, y, w, h int32) windows.HWND {
		return windows.HWND(pCreateWindowExW.Call(0,
			uintptr(unsafe.Pointer(toUTF16(class))),
			uintptr(unsafe.Pointer(toUTF16(text))),
			WS_CHILD|WS_VISIBLE|style,
			uintptr(x), uintptr(y), uintptr(w), uintptr(h),
			uintptr(hwnd), 0, uintptr(hInst), 0)[0])
	}
	ui.hwndStatus = createChild("STATIC", "中转连接: …", 0, 16, 12, 660, 24)
	ui.hwndAttached = createChild("STATIC", "本地接入: …", 0, 16, 40, 660, 24)
	ui.hwndLog = createChild("EDIT", "", ES_READONLY|ES_MULTILINE|ES_AUTOVSCROLL|WS_VSCROLL, 16, 72, 660, 340)

	font := pGetStockObject.Call(DEFAULT_GUI_FONT)[0]
	for _, h := range []windows.HWND{ui.hwndStatus, ui.hwndAttached, ui.hwndLog} {
		pSendMessageW.Call(uintptr(h), 0x0030 /*WM_SETFONT*/, font, 1) // DEFAULT_GUI_FONT 可显示 CJK
	}

	pSetTimer.Call(uintptr(hwnd), timerID, 250, 0)

	var m msg
	for {
		r, _, err := pGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 {
			return nil
		}
		pTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		pDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
		_ = err
	}
}
```

（`Bg` 背景刷、`err != syscall.Errno(0)` 等细节实现时以可编译+可显示为准修正——CreateSolidBrush 或 GetSysColorBrush(15=COLOR_BTNFACE)。）

- [ ] **Step 2: 实现 main.go**

```go
//go:build windows

package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/alpha/ada-vinci/internal/agent"
	"github.com/alpha/ada-vinci/internal/execengine"
)

func main() {
	var o agent.Overrides
	flag.StringVar(&o.ConfigPath, "config", "", "配置文件路径")
	flag.StringVar(&o.Relay, "relay", "", "relay base URL 覆盖")
	flag.StringVar(&o.Token, "token", "", "token 覆盖")
	flag.StringVar(&o.Name, "name", "", "机器名覆盖")
	flag.Parse()

	exe, _ := os.Executable()
	dir := filepath.Dir(exe)
	cfg, cfgErr := agent.LoadConfig(dir, o)
	execengine.AgentVersion = agent.Version

	var ag *agent.Agent
	var cancel context.CancelFunc
	var logFile *os.File
	if cfgErr == nil {
		ag = agent.New(cfg, agent.DefaultOptions())
		ctx, c := context.WithCancel(context.Background())
		cancel = c
		go func() { _ = ag.Run(ctx) }()
		// 日志落盘：无控制台 GUI 的唯一事后取证通道（spec §5.2）
		logFile, _ = os.OpenFile(filepath.Join(dir, "ada-agent.log"),
			os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	}

	var lastStatus agent.Status
	firstLog := true
	onTimer := func() {
		if ag != nil {
			st := ag.Status()
			if st != lastStatus {
				relayLine := "中转连接: " + st.State.String()
				if st.State == agent.StateReconnecting {
					relayLine += fmt.Sprintf("（%ds 后重试）", int(st.RetryIn.Seconds())+1)
				}
				if st.FatalErr != "" {
					relayLine += "  " + st.FatalErr
				}
				attachLine := fmt.Sprintf("本地接入: %d 台客户端", st.AttachedCount)
				setStatusLines(relayLine, attachLine)
				lastStatus = st
			}
			for _, l := range ag.Logs().DrainAll() {
				appendLogLine(l)
				if logFile != nil {
					fmt.Fprintln(logFile, time.Now().Format("15:04:05"), l)
				}
			}
		}
		if firstLog && cfgErr != nil {
			appendLogLine("配置错误: " + cfgErr.Error())
			setStatusLines("中转连接: 已停止（配置错误）", "本地接入: 0")
			firstLog = false
		}
	}
	// setStatusLines/appendLogLine 是 ui_windows.go 里 appUI 方法经包级单例的薄封装
	//（runUI 返回后句柄才存在——改为 runUI(onTimer) 前先构造 appUI 单例）。

	_ = uiMain(onTimer) // runUI 包装
	if cancel != nil {
		cancel()
		time.Sleep(300 * time.Millisecond)
	}
	if logFile != nil {
		logFile.Close()
	}
}
```

（onTimer 引用的句柄在 runUI 内创建——实现时把 `appUI` 提为包级单例 `var theUI *appUI`，`setStatusLines/appendLogLine` 判 nil 后转调，即 UI 未建好前安全。）

- [ ] **Step 3: 交叉编译验证**

```bash
GOOS=windows GOARCH=amd64 go build -ldflags "-H=windowsgui" -o /tmp/ada-agent.exe ./agent/windows
```
Expected: 产出 exe，无编译错误。

- [ ] **Step 4: Commit**

```bash
git add agent/windows/
git commit -m "feat(agent/windows): Win32 原生窗口——消息循环/SetTimer 轮询刷新/只读日志窗/DPI 感知/日志落盘"
```

---

### Task 18: 构建产物、README 与终验

**Files:**
- Modify: `README.md`（追加 agent 章节）
- Create: 无新代码

**Interfaces:**
- Consumes: 全部。
- Produces: 文档 + 最终绿灯证明；真机验收清单移交用户（spec §6.3，机器在用户手里）。

- [ ] **Step 1: README 追加 agent 章节**

内容要点（写入 README.md「使用」节后）：

```markdown
## Agent（Windows / Linux）

### 配置

exe 同目录 `ada-agent.json`：

```json
{"relayURL": "https://your-relay.example.com", "token": "机器token", "name": "web-server"}
```

命令行覆盖：`-config <path>` `-relay <url>` `-token <tok>` `-name <n>`。

### 构建

Windows（无控制台窗口）：
```bash
GOOS=windows GOARCH=amd64 go build -ldflags "-H=windowsgui -X github.com/alpha/ada-vinci/internal/agent.Version=$(git describe --tags --always)" -o ada-agent.exe ./agent/windows
```

Linux：
```bash
GOOS=linux GOARCH=amd64 go build -X github.com/alpha/ada-vinci/internal/agent.Version=$(git describe --tags --always) -o ada-agent ./agent/linux
```

### 运行

- Windows：双击或命令行启动；日志见窗口与同目录 `ada-agent.log`
- Linux：`./ada-agent`；SSH 会话掉线即退出，持久运行建议 `tmux` 或 `systemd --user`

### MCP 工具

exec（流式）/ file_read / file_write / file_edit / file_list / file_stat / file_delete / process_list / process_kill / system_info——契约见 protocol.md §10.1。
```

- [ ] **Step 2: 全仓终验**

```bash
go test -race ./... && go vet ./... && gofmt -l . && GOOS=windows go build ./... && GOOS=linux go build ./...
```
Expected: 全绿无输出。

- [ ] **Step 3: Commit**

```bash
git add README.md
git commit -m "docs(p2): agent 配置/构建/运行说明与真机验收指引"
```

- [ ] **Step 4: 移交真机验收**

输出 spec §6.3 清单（Windows ①-⑨ / Linux ①-⑥ + Windows 真机 `go test ./...`）给用户执行；全部通过后 P2 收官（合并分支按当时工作流决定）。

---

## 自审记录（Self-Review）

1. **Spec 覆盖**：§2 包结构→T2/5/6/14；§3 配置→T2、连接注册→T5、重连致命→T1/T5/T14、两状态→T4/T14、路由→T13/T14；§4 MCP 承载→T6、工具表→T7/T12、exec 流水线→T8-T11、错误码→T6、行上限→T6（MaxLineBytes）；§5 UI 契约→T4、Win32→T17、TUI→T16、配置缺失→T2/T16/T17；§6 测试验收→T15/T18 + 各任务 TDD。无缺口。
2. **占位扫描**：T5 连接测试的 goroutine 轮询、T11 gbkReader 边界、T14 集成脚手架处标注了「实现时确定化」——这些是计划内显式标注的实现自由度，非 TBD；执行者须以对应测试绿为准。
3. **类型一致性**：`toolHandler` 签名在 T6 定义、T8 统一改为 `(e *engine, ctx, args)`（T7/T12 同步）——已在 T8 步骤中显式声明该变更与回归要求；`HandshakeError/FatalError/ErrVersionMismatch` 跨 T1/T5/T14 一致；`execengine.AgentVersion` 在 T6 定义、T16/T17 覆盖。**已对 `internal/proto` 实测核验**（control.go/channel.go/session.go）：`RegisteredEvent{Type,ProtoVersion,Attached}`、`AttachEvent{Type,Client,Channels}`、`DetachEvent{Type,Client}`、`ErrorEvent{Type,Code}`、`CloseError{Reason uint16}` + `CloseRejected`、`proto.HandlerFunc` 均存在且字段与计划引用一致；T12 `processList/systemInfo` 签名已统一为 `(ctx, args)`（与测试调用一致）。
4. **注入面说明**：exec 工具的 shell 语义（`/bin/sh -c`、`cmd /d /s /c`）是 spec §4.3 的用户既定设计——本产品即「AI 操作自己远端机器」的通道，token 认证 + 个人自用是信任边界（spec §4.2 明示不加沙箱的理由）。转义函数（shellQuote/windowsQuote）只用于 args 单词级拼接，不改变该前提。
