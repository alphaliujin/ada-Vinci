# 三端 agent 终端界面统一升级 — 实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让三端 agent 的终端统一展示机器名、版本、中转状态、本地接入、流量与带时间/级别的日志；Linux TUI 获得固定状态栏与可滚动日志视口，Windows 补齐重载与流量，macOS 补齐版本/配置/最后错误。

**Architecture:** 先在 Go 核心的 `internal/agent` 补齐流量计数与结构化日志，再分别升级三端 UI；Swift 侧独立升级 `LogQueue`/`Agent` 与菜单栏面板。协议零改动，所有信息来自现有状态与日志流。

**Tech Stack:** Go 1.27、Bubble Tea v1.3.10、lipgloss v1.1.0（已在模块图中）、Win32（golang.org/x/sys/windows）、Swift 5 / SwiftUI / XCTest。

**Spec:** `docs/superpowers/specs/2026-11-28-agent-terminal-ui-design.md`

## Global Constraints

- 协议 v1 冻结：不得新增帧、事件、通道类型或 MCP 工具。
- 远端 agent 零安装：只替换便携二进制/应用；不得引入安装步骤。
- Go 依赖只允许把 `lipgloss`、`go-runewidth` 从 indirect 提升为 direct；不得新增外部下载。
- 文案精确值：`未接入` / `已接入（n）`；流量 `0 B`、`1.0 KiB`、`1.5 MiB`；状态词 `连接中` / `已连接` / `重连中` / `已停止`。
- 日志行格式：`HH:MM:SS  文本`，Warn/Error 为 `HH:MM:SS  警告  文本` / `HH:MM:SS  错误  文本`。
- 流量方向：`↑` = BytesOut（发给 relay），`↓` = BytesIn（从 relay 收到）。
- 计数器：同一 Agent 实例内累计，重连不清零；重载配置新建实例后归零。
- `LastError`（Go）/ `lastError`（Swift）：非致命错误写入，注册成功后清空；致命错误仍只走 `FatalErr`。
- Windows GUI 无法在本机真机验证：以交叉编译 + `internal/agent` 单测 + 真机清单兜底。

## Review Focus

- **日志时间戳**：每条日志必须有非零时间；忘记在入队时打时间会让三端显示 `00:00:00`。Task 2 测试锁定。
- **暂停跟随时的新日志**：用户上滚暂停后，新日志不得把视口拉回底部。Task 3 测试锁定。
- **CJK 截断**：宽字符日志不得撑破头部/脚部宽度。Task 3 测试锁定。
- **失败 I/O 不计数**：Send 返回错误时不得计入流量；Recv 只按实际返回的字节计数（即使同时返回错误）。Task 1 测试锁定。
- **lastError 不残留**：一次瞬时错误后成功注册，红色错误提示必须消失。Task 1（Go）与 Task 7（Swift）测试锁定。
- **Windows 重载竞态**：UI 定时器不得在 agent 指针被替换时读到半初始化状态。Task 5 的 `-race` 测试锁定。

---

### Task 1: Go 核心流量计数与 LastError

**Files:**
- Create: `internal/agent/traffic.go`
- Create: `internal/agent/traffic_test.go`
- Modify: `internal/agent/status.go`（`Status` 增加字段）
- Modify: `internal/agent/agent.go`
- Test: `internal/agent/agent_test.go`（追加用例）

**Interfaces:**
- Consumes: `proto.Transport`（`Send([]byte) error`、`Recv() ([]byte, error)`、`Close() error`）、`Dialer`。
- Produces:
  - `type trafficStats struct{ ... }`，方法 `addIn(int)`、`addOut(int)`、`snapshot() (in, out int64)`
  - `func countingDialer(base Dialer, stats *trafficStats) Dialer`
  - `Status.BytesIn int64`、`Status.BytesOut int64`、`Status.LastError string`
  - `(*Agent).Status()` 返回累计流量与最近非致命错误

- [ ] **Step 1: 写失败的计数测试**

在 `internal/agent/traffic_test.go` 写：

```go
func TestCountingTransportCountsSuccessfulIO(t *testing.T) {
    fake := &fakeTransport{recv: [][]byte{[]byte("abc")}}
    stats := &trafficStats{}
    ct := &countingTransport{inner: fake, stats: stats}
    if err := ct.Send([]byte("hello")); err != nil { t.Fatal(err) }
    if _, err := ct.Recv(); err != nil { t.Fatal(err) }
    in, out := stats.snapshot()
    if in != 3 || out != 5 { t.Fatalf("in=%d out=%d", in, out) }
}

func TestCountingTransportSkipsFailedSend(t *testing.T) {
    fake := &fakeTransport{sendErr: errors.New("boom")}
    stats := &trafficStats{}
    ct := &countingTransport{inner: fake, stats: stats}
    _ = ct.Send([]byte("hello"))
    if _, out := stats.snapshot(); out != 0 { t.Fatalf("out=%d", out) }
}

func TestCountingTransportCountsRecvBytesWithError(t *testing.T) {
    fake := &fakeTransport{recv: [][]byte{[]byte("abc")}, recvErr: io.EOF}
    stats := &trafficStats{}
    ct := &countingTransport{inner: fake, stats: stats}
    if _, err := ct.Recv(); err == nil { t.Fatal("应返回错误") }
    if in, _ := stats.snapshot(); in != 3 { t.Fatalf("in=%d", in) }
}
```

同文件定义测试用 `fakeTransport`（记录 `sendErr`/`recvErr`、按 `recv` 队列返回字节）。

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./internal/agent -run 'TestCountingTransport' -v`
Expected: FAIL，`undefined: trafficStats` / `undefined: countingTransport`

- [ ] **Step 3: 实现 `internal/agent/traffic.go`**

实现 `trafficStats`（mutex 保护）、`countingTransport`（Send 成功才 addOut；Recv 返回的字节数 > 0 才 addIn，无论是否同时返回错误）、`countingDialer`（`base == nil` 时使用 `defaultDialer`，拨号成功后包一层）。

- [ ] **Step 4: 运行计数测试确认通过**

Run: `go test ./internal/agent -run 'TestCountingTransport' -v`
Expected: PASS

- [ ] **Step 5: 写失败的 LastError 测试**

在 `internal/agent/agent_test.go` 追加：

```go
func TestLastErrorSetThenClearedOnConnect(t *testing.T) {
    rs := newRelayStub(t)
    var failed atomic.Bool
    d := func(ctx context.Context, url string, h http.Header) (proto.Transport, error) {
        if failed.CompareAndSwap(false, true) {
            return nil, errors.New("dial boom")
        }
        return rs.d.dial(ctx, url, h)
    }
    a := New(&Config{RelayURL: "https://r.example.com", Token: "tok", Name: "n"}, fastOpts(d))
    ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
    defer cancel()
    go func() { _ = a.Run(ctx) }()
    deadline := time.Now().Add(500 * time.Millisecond)
    for a.Status().LastError == "" && time.Now().Before(deadline) {
        time.Sleep(5 * time.Millisecond)
    }
    if a.Status().LastError == "" { t.Fatal("拨号失败后 LastError 应非空") }
    go rs.acceptOnce(t, true)
    waitState(t, a, StateConnected)
    if got := a.Status().LastError; got != "" {
        t.Fatalf("注册成功后 LastError 应清空，got %q", got)
    }
}
```

- [ ] **Step 6: 运行测试确认失败**

Run: `go test ./internal/agent -run TestLastErrorSetThenClearedOnConnect -v`
Expected: FAIL，`a.Status().LastError` 不存在（或始终为空）

- [ ] **Step 7: 实现状态字段与生命周期**

`Status` 增加三个字段；`Agent` 增加 `traffic *trafficStats` 与 `lastError string`；`New` 初始化 `traffic`；`Status()` 先取状态锁快照，再取流量快照（不嵌套锁）；`Run` 用 `countingDialer(a.opts.Dialer, a.traffic)` 调用 `Connect`；非致命连接失败、会话断开、tcp-forward 拨号失败写入 `lastError`（tcp-forward 文本为 `tcp-forward: …`，与 Swift 对齐）；进入 `StateConnected` 时**先在同一把锁内清空 `lastError`，再迁移状态**（保证观察到 connected 时 LastError 已为空）。

- [ ] **Step 8: 运行整个 agent 包**

Run: `go test -race ./internal/agent`
Expected: PASS

- [ ] **Step 9: 提交**

```bash
git add internal/agent/traffic.go internal/agent/traffic_test.go internal/agent/status.go internal/agent/agent.go internal/agent/agent_test.go
git commit -m "feat(agent): 流量计数与最近错误状态"
```

---

### Task 2: Go 结构化日志与格式化

**Files:**
- Modify: `internal/agent/status.go`
- Create: `internal/agent/format.go`
- Create: `internal/agent/format_test.go`
- Modify: `internal/agent/agent.go`
- Modify: `internal/agent/status_test.go`
- Modify: `internal/agent/agent_test.go`
- Modify: `agent/linux/main.go`、`agent/win/main.go`（仅为编译适配：DrainAll 结果取 `.Text`）

**Interfaces:**
- Consumes: Task 1 的 `Status`。
- Produces:
  - `type LogLevel int`，常量 `LogInfo`、`LogWarn`、`LogError`
  - `type LogEntry struct { Time time.Time; Level LogLevel; Text string }`
  - `(*LogQueue).Push(text string)`（Info 快捷方式）、`(*LogQueue).PushLevel(level LogLevel, text string)`
  - `(*LogQueue).DrainAll() []LogEntry`
  - `func FormatBytes(n int64) string`
  - `func FormatAttached(n int) string`
  - `func LevelLabel(l LogLevel) string`
  - `func FormatLogLine(e LogEntry) string`

- [ ] **Step 1: 写失败的日志队列测试**

把 `status_test.go` 的日志断言改为 `LogEntry`（`got[0].Text`），并追加：

```go
func TestLogQueueStampsTimeAndLevel(t *testing.T) {
    q := NewLogQueue(4)
    before := time.Now()
    q.PushLevel(LogWarn, "w")
    got := q.DrainAll()
    if len(got) != 1 || got[0].Level != LogWarn || got[0].Text != "w" {
        t.Fatalf("got %+v", got)
    }
    if got[0].Time.Before(before) || got[0].Time.After(time.Now()) {
        t.Fatalf("时间戳不在入队区间: %v", got[0].Time)
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `go test ./internal/agent -run 'TestLogQueue' -v`
Expected: FAIL，`LogWarn` / `LogEntry` 未定义

- [ ] **Step 3: 实现日志模型并修正调用点**

在 `status.go` 定义 `LogLevel`/`LogEntry`，`LogQueue` 内部改存 `LogEntry`；`Push` 调 `PushLevel(LogInfo, text)`；`DrainAll` 返回 `[]LogEntry` 且空队列零分配。`agent.go` 的日志调用按级别调整：连接失败/会话断开 `LogWarn`，tcp-forward 拨号失败 `LogError`，其余 `LogInfo`；`markStopped` 补一条 `LogError`。两个 `main.go` 的 drain 循环改为取 `entry.Text`；`agent_test.go` 里对 `DrainAll()` 的 `strings.Join`/`strings.Contains` 断言改为先取 `.Text`，以保持编译与语义。

- [ ] **Step 4: 写失败的格式化测试**

`format_test.go`：

```go
func TestFormatBytes(t *testing.T) {
    cases := map[int64]string{0: "0 B", 1023: "1023 B", 1024: "1.0 KiB", 1536: "1.5 KiB", 1572864: "1.5 MiB"}
    for n, want := range cases {
        if got := FormatBytes(n); got != want { t.Fatalf("%d: got %q want %q", n, got, want) }
    }
}

func TestFormatLogLine(t *testing.T) {
    tm := time.Date(2026, 11, 28, 9, 5, 7, 0, time.Local)
    if got := FormatLogLine(LogEntry{Time: tm, Text: "hi"}); got != "09:05:07  hi" {
        t.Fatalf("got %q", got)
    }
    if got := FormatLogLine(LogEntry{Time: tm, Level: LogWarn, Text: "hi"}); got != "09:05:07  警告  hi" {
        t.Fatalf("got %q", got)
    }
}

func TestFormatAttached(t *testing.T) {
    if FormatAttached(0) != "未接入" || FormatAttached(3) != "已接入（3）" { t.Fatal("文案不符") }
}
```

- [ ] **Step 5: 运行确认失败**

Run: `go test ./internal/agent -run 'TestFormat' -v`
Expected: FAIL，`FormatBytes` 等未定义

- [ ] **Step 6: 实现 `internal/agent/format.go`**

`FormatBytes` 用 1024 进制、B 不带小数、KiB 起保留 1 位；`FormatLogLine` 用 `15:04:05` 与两个空格分隔；`LevelLabel` 返回空串/警告/错误。

- [ ] **Step 7: 运行 agent 包全测**

Run: `go test -race ./internal/agent && go build ./...`
Expected: PASS

- [ ] **Step 8: 提交**

```bash
git add internal/agent/status.go internal/agent/format.go internal/agent/format_test.go internal/agent/status_test.go internal/agent/agent.go internal/agent/agent_test.go agent/linux/main.go agent/win/main.go
git commit -m "feat(agent): 结构化日志与共享格式化"
```

---

### Task 3: Linux 日志视口组件

**Files:**
- Create: `agent/linux/logview.go`
- Create: `agent/linux/logview_test.go`

**Interfaces:**
- Consumes: `agent.LogEntry`、`agent.FormatLogLine`。
- Produces（包内）：
  - `type logView struct{ ... }`
  - `func newLogView(capacity int) logView`
  - `func (v *logView) append(entries []agent.LogEntry)`
  - `func (v *logView) setSize(width, height int)`
  - `func (v *logView) visible() []agent.LogEntry`
  - `func (v *logView) scrollUp(n int)`、`scrollDown(n int)`、`toTop()`、`toBottom()`、`toggleFollow()`
  - `func (v *logView) newCount() int`（暂停时视口下方的新日志数）
  - `func truncateToWidth(s string, width int) string`

- [ ] **Step 1: 写失败的视口测试**

```go
func TestLogViewFollowsNewEntries(t *testing.T) {
    v := newLogView(100)
    v.setSize(80, 3)
    v.append(logsWithText("a", "b", "c", "d"))
    got := texts(v.visible())
    if strings.Join(got, ",") != "b,c,d" { t.Fatalf("got %v", got) }
    v.append(logsWithText("e"))
    if got := texts(v.visible()); got[len(got)-1] != "e" { t.Fatalf("跟随失败: %v", got) }
}

func TestLogViewPauseOnScrollUpAndResume(t *testing.T) {
    v := newLogView(100)
    v.setSize(80, 2)
    v.append(logsWithText("a", "b", "c", "d", "e"))
    v.scrollUp(2)
    if v.newCount() != 2 { t.Fatalf("newCount=%d", v.newCount()) }
    v.append(logsWithText("f"))
    if got := texts(v.visible()); got[0] != "b" || got[1] != "c" { t.Fatalf("暂停后视口被移动: %v", got) }
    v.toBottom()
    if v.newCount() != 0 { t.Fatal("回底后应恢复跟随") }
}
```

再补：容量裁剪、`scrollUp` 到顶钳制、`truncateToWidth("中文abc", 5)` 不超宽且以 `…` 结尾。

- [ ] **Step 2: 运行确认失败**

Run: `go test ./agent/linux -run TestLogView -v`
Expected: FAIL，`newLogView` 未定义

- [ ] **Step 3: 实现 `logview.go`**

`offset` 表示"距底部的条目数"，`0` 即跟随；`follow` 与 `offset` 由操作共同维护：`scrollUp` 增加 offset 并关闭 follow；`scrollDown`/`toBottom` 减到 0 时打开 follow；`append` 在 follow 时保持 offset=0，在暂停时把 offset 增加新条目数（视口内容保持不动）；`visible` 返回 `[len-height-offset, len-offset)` 的钳制窗口；截断用 `runewidth.RuneWidth` 按显示宽度计算。

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./agent/linux -run TestLogView -v`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add agent/linux/logview.go agent/linux/logview_test.go
git commit -m "feat(agent-linux): 日志视口组件"
```

---

### Task 4: Linux TUI 布局与交互

**Files:**
- Modify: `agent/linux/main.go`
- Create: `agent/linux/ui.go`
- Create: `agent/linux/ui_test.go`
- Modify: `go.mod`、`go.sum`（`go mod tidy` 提升 lipgloss / go-runewidth 为 direct）

**Interfaces:**
- Consumes: Task 1–3 的 `agent.Status`、`agent.LogEntry`、`FormatBytes`、`FormatAttached`、`FormatLogLine`、`logView`。
- Produces:
  - `type model struct { ... }`（bubbletea 模型）
  - `func newModel(cfg *agent.Config, agent *agent.Agent, cancel context.CancelFunc, err string) model`
  - `func (m model) Init() tea.Cmd`、`Update(tea.Msg) (tea.Model, tea.Cmd)`、`View() string`

- [ ] **Step 1: 写失败的渲染测试**

```go
func TestViewModelShowsHeaderStatusAndTraffic(t *testing.T) {
    m := newModel(&agent.Config{Name: "box", SourcePath: "/tmp/agent-linux.json"}, nil, nil, "")
    m.status = agent.Status{State: agent.StateConnected, AttachedCount: 1, BytesIn: 2048, BytesOut: 1024}
    m.width, m.height = 100, 20
    out := m.View()
    for _, want := range []string{"agent-linux dev — box", "配置: /tmp/agent-linux.json",
        "中转连接: 已连接", "本地接入: 已接入（1）", "↑1.0 KiB", "↓2.0 KiB"} {
        if !strings.Contains(out, want) { t.Fatalf("缺少 %q:\n%s", want, out) }
    }
}

func TestViewModelShowsLastErrorOnlyWhenSet(t *testing.T) {
    m := newModel(&agent.Config{Name: "box"}, nil, nil, "")
    m.width, m.height = 100, 20
    if strings.Contains(m.View(), "最后错误") { t.Fatal("无错误时不应显示") }
    m.status.LastError = "连接失败: boom"
    if !strings.Contains(m.View(), "最后错误: 连接失败: boom") { t.Fatal("应显示最后错误") }
}
```

再补：`tickMsg` 追加日志并按需跟随、`f` 切换跟随、`?` 帮助、`WindowSizeMsg` 后视口高度、配置错误视图含错误文本且 `q` 退出。

- [ ] **Step 2: 运行确认失败**

Run: `go test ./agent/linux -run TestViewModel -v`
Expected: FAIL，`newModel` 未定义

- [ ] **Step 3: 实现 `ui.go` 与 `main.go` 改造**

布局：标题行（`agent-linux <version> — <name>` + 右对齐配置路径）、状态行（中转/接入/流量）、可选最后错误行、分隔线、日志视口、分隔线、脚部。脚部含滚动键位、跟随状态、暂停时 `已暂停 · n 条新日志`；`?` 展开帮助。`View` 按 `width` 截断；`height` 计算视口高度并钳制 ≥1。键位：`q`/`ctrl+c`、`↑`/`k`、`↓`/`j`、`pgup`/`pgdown`、`g`、`G`、`f`、`?`。`main.go` 构造 model、启动 agent、退出时取消并有界等待（沿用现有 2s 收尾）。

- [ ] **Step 4: 运行测试确认通过**

Run: `go test -race ./agent/linux`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add agent/linux/main.go agent/linux/ui.go agent/linux/ui_test.go go.mod go.sum
git commit -m "feat(agent-linux): 固定状态栏与可滚动日志终端"
```

---

### Task 5: Windows agentHost

**Files:**
- Create: `agent/win/host.go`
- Create: `agent/win/host_test.go`

**Interfaces:**
- Consumes: `agent.LoadConfig`、`agent.New`、`agent.Options`、`agent.Logs().DrainAll()`、`agent.Status()`。
- Produces:
  - `type hostSnapshot struct { status agent.Status; logs []agent.LogEntry; cfgErr error; machine string; version string; configPath string }`
  - `func newAgentHost(dir, exeName string, overrides agent.Overrides, opts agent.Options) *agentHost`
  - `func (h *agentHost) Start()`、`Restart()`、`Stop()`
  - `func (h *agentHost) Snapshot() hostSnapshot`

`host.go` 不带 build tag，以便在 macOS 上 `go test`；测试使用注入的 `agent.Options.Dialer`。

- [ ] **Step 1: 写失败的 host 测试**

```go
func TestHostConfigErrorThenReload(t *testing.T) {
    dir := t.TempDir()
    opts := fastHostOpts(func(context.Context, string, http.Header) (proto.Transport, error) {
        return nil, errors.New("no relay")
    })
    h := newAgentHost(dir, "agent-win.exe", agent.Overrides{}, opts)
    h.Start()
    if snap := h.Snapshot(); snap.cfgErr == nil { t.Fatal("缺配置应报错") }
    os.WriteFile(filepath.Join(dir, "agent-win.json"),
        []byte(`{"relayURL":"https://r.example.com","token":"t","name":"box"}`), 0o600)
    h.Restart()
    snap := h.Snapshot()
    if snap.cfgErr != nil || snap.machine != "box" { t.Fatalf("重载失败: %+v", snap) }
    if !strings.Contains(strings.Join(texts(snap.logs), "\n"), "配置:") {
        t.Fatalf("应记录配置路径: %+v", snap.logs)
    }
    h.Stop()
}
```

再补：`TestHostSnapshotConcurrentWithRestart`（20 次 Restart + 并发 Snapshot，`-race` 下无竞态）、`Stop` 有界。同文件定义 `fastHostOpts(d Dialer) agent.Options`（复制 `agent.DefaultOptions()`，缩短注册超时/退避并注入 Dialer）与 `texts([]agent.LogEntry) []string` 测试助手。

- [ ] **Step 2: 运行确认失败**

Run: `go test ./agent/win -run TestHost -v`
Expected: FAIL，`newAgentHost` 未定义

- [ ] **Step 3: 实现 `host.go`**

`Start`：`LoadConfig` → 失败记录 `cfgErr`；成功则记录配置路径日志、创建 Agent、`go Run`。`Restart`：`Stop` 后 `Start`。`Stop`：取消 ctx 并在锁外等待 `done`（最多 2s），然后清空指针。`Snapshot`：锁内取 agent 指针与 `cfgErr`/name/version/configPath 快照，锁外调用 `Status()`/`DrainAll()`（避免持锁等待）。所有字段受同一把 mutex 保护。

- [ ] **Step 4: 运行测试确认通过**

Run: `go test -race ./agent/win -run TestHost -v`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add agent/win/host.go agent/win/host_test.go
git commit -m "feat(agent-win): 可重载的 agent host"
```

---

### Task 6: Windows 窗口信息与重载按钮

**Files:**
- Modify: `agent/win/main.go`
- Modify: `agent/win/ui_windows.go`

**Interfaces:**
- Consumes: Task 5 的 `agentHost`/`hostSnapshot`；Task 1–2 的 `FormatBytes`、`FormatAttached`、`FormatLogLine`。
- Produces: `runUI(title string, onTimer, onReload func()) error`；`setStatusLines(relay, attached, info, lastError string)`；`setWindowTitle(title string)`。

- [ ] **Step 1: 改造 `main.go`**

用 `newAgentHost` 替换裸的 `ag/cancel/runDone`；`onTimer` 调 `Snapshot()`，渲染：
- `snap.cfgErr != nil` 时：中转连接行显示 `配置错误: <err>`，其余状态行留空；日志窗记录同一错误。
- `中转连接: <状态>`（重连中带 `（Xs 后重试）`，致命错误追加 `FatalErr`）
- `本地接入: ` + `agent.FormatAttached` + `    流量: ↑` + `agent.FormatBytes(BytesOut)` + `  ↓` + `agent.FormatBytes(BytesIn)`
- `机器: <name>    版本: <version>`
- `最后错误: <LastError>`（空则传空串）
- 机器名变化时调用 `setWindowTitle("agent-win — " + name)`。
日志：文件写入 `entry.Time.Format("2006-01-02 15:04:05") + "  " + agent.LevelLabel + "  " + entry.Text`；窗口用 `agent.FormatLogLine(entry)`。`onReload` 起 goroutine 调 `host.Restart()`。

- [ ] **Step 2: 改造 `ui_windows.go`**

窗口 760×520；新增第四个 STATIC（最后错误）与 `BUTTON`（`重新加载配置`）。常量 `WM_COMMAND = 0x0111`、`BN_CLICKED = 0`、`idReload = 1001`。`WM_COMMAND` 低字等于 `idReload` 时调用 `onReload`。`runUI` 增加 `onReload` 参数；保存主窗口句柄以支持 `setWindowTitle`。`appUI` 增加 `hwndTitle`/`hwndInfo`/`hwndLastErr`/`hwndReload`，日志 EDIT 下移并加高。

- [ ] **Step 3: 交叉编译验证**

Run: `GOOS=windows GOARCH=amd64 go build -o /tmp/agent-win.exe ./agent/win`
Expected: 构建成功，无输出

Run: `go vet ./agent/win`
Expected: 无输出

- [ ] **Step 4: 提交**

```bash
git add agent/win/main.go agent/win/ui_windows.go
git commit -m "feat(agent-win): 流量/版本/最后错误与配置重载"
```

---

### Task 7: macOS 核心结构化日志与 lastError

**Files:**
- Modify: `AdaCore/Sources/AgentMac/LogQueue.swift`
- Modify: `AdaCore/Sources/AgentMac/Agent.swift`
- Test: `AdaCore/Tests/AgentMacTests/LogQueueTests.swift`
- Test: `AdaCore/Tests/AgentMacTests/AgentTests.swift`

**Interfaces:**
- Produces:
  - `public enum LogLevel: Int, Sendable, Equatable { case info, warn, error }`
  - `public struct LogEntry: Sendable, Equatable { public let date: Date; public let level: LogLevel; public let text: String }`
  - `func append(_ line: String)`（Info）、`func append(level: LogLevel, _ line: String)`
  - `func snapshot() -> [LogEntry]`
  - `Agent.lastError` 在注册成功后清空

- [ ] **Step 1: 更新 LogQueue 测试**

```swift
func testKeepsOnlyLatestCapacityInOrder() {
    let q = LogQueue(capacity: 3)
    q.append("a"); q.append("b"); q.append("c"); q.append("d")
    XCTAssertEqual(q.snapshot().map(\.text), ["b", "c", "d"])
}

func testStampsLevelAndDate() {
    let q = LogQueue()
    let before = Date()
    q.append(level: .warn, "w")
    let entry = q.snapshot()[0]
    XCTAssertEqual(entry.level, .warn)
    XCTAssertEqual(entry.text, "w")
    XCTAssertGreaterThanOrEqual(entry.date, before)
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd AdaCore && swift test --filter LogQueueTests`
Expected: FAIL，`LogEntry`/`map(\.text)` 不匹配

- [ ] **Step 3: 实现 LogQueue**

`LogEntry` 入队时打 `Date()`；`append(_:)` 调 `append(level: .info, line)`；容量裁剪与并发安全保持现状。

- [ ] **Step 4: 更新 Agent 日志级别并写 lastError 测试**

`Agent.swift`：连接成功、状态、客户端接入/断开 → `.info`；会话断开 → `.warn`；非致命连接/握手/心跳失败 → `.warn`（文本为 `连接失败: …` / `心跳失败: …`）；tcp-forward 失败与致命握手错误（unauthorized/versionMismatch/machineMismatch）→ `.error`（文本为 `tcp-forward: …` / `致命错误: …`，不要再带 `错误: ` 前缀，避免 Task 8 叠加级别标签后重复）；进入 `.connected` 前清空 `lastError`（保证观察到 connected 时 lastError 已为 nil）。在 `AgentTests.swift` 增加：

```swift
func testLastErrorClearedAfterSuccessfulConnect() async throws {
    let dialer = await ScriptedDialer.make(transports: 1)
    let firstAttempt = FirstAttempt()
    var options = AgentOptions()
    options.dialer = { url, headers in
        if await firstAttempt.shouldFail() { throw TransportError.closed }
        return try await dialer.next(url, headers)
    }
    options.statusProbe = { _, _ in nil }
    options.registerTimeout = .seconds(1)
    options.backoffBase = .milliseconds(20)
    options.backoffMax = .milliseconds(20)
    options.backoffJitter = 0
    let agent = Agent(config: AgentConfig(relayURL: URL(string: "https://relay.test")!,
                                          token: "tok", name: "mac-mini"), options: options)
    let task = Task { try await agent.run() }
    defer { task.cancel() }
    let relay = await dialer.relay(0)
    _ = await relay.nextEvent(timeout: .seconds(2))
    // 第一次拨号失败后、注册成功前：lastError 必须是失败的原始信息，且日志含 Warn 级“连接失败”。
    let before = await agent.status()
    XCTAssertNotNil(before.lastError)
    XCTAssertTrue(agent.logs.snapshot().contains { $0.level == .warn && $0.text.contains("连接失败") })
    try await relay.sendEvent(Data(#"{"type":"registered","protoVersion":1,"machineName":"mac-mini","attached":false}"#.utf8))
    try await Task.sleep(for: .milliseconds(100))
    let status = await agent.status()
    XCTAssertEqual(status.state, .connected)
    XCTAssertNil(status.lastError, "注册成功后 lastError 应清空")
    await agent.stop(); await relay.close()
}

actor FirstAttempt {
    private var count = 0
    func shouldFail() -> Bool { count += 1; return count == 1 }
}
```

- [ ] **Step 5: 运行测试确认通过**

Run: `cd AdaCore && swift test`
Expected: 全部 PASS

- [ ] **Step 6: 提交**

```bash
git add AdaCore/Sources/AgentMac/LogQueue.swift AdaCore/Sources/AgentMac/Agent.swift AdaCore/Tests/AgentMacTests/LogQueueTests.swift AdaCore/Tests/AgentMacTests/AgentTests.swift
git commit -m "feat(adacore): 结构化日志与 lastError 生命周期"
```

---

### Task 8: macOS 菜单栏信息与日志格式

**Files:**
- Modify: `agent/mac/Sources/AgentMacUI/StatusFormat.swift`
- Modify: `agent/mac/Sources/AgentMacUI/AgentViewModel.swift`
- Modify: `agent/mac/Sources/AgentMacUI/StatusPanelView.swift`
- Modify: `agent/mac/project.yml`
- Test: `agent/mac/Tests/AgentMacUITests/StatusFormatTests.swift`

**Interfaces:**
- Consumes: Task 7 的 `LogEntry`/`LogLevel`；`agent.AgentStatus`。
- Produces:
  - `StatusFormat.bytes(_ value: Int64) -> String`（与 Go 完全一致）
  - `StatusFormat.logTime(_ date: Date, timeZone: TimeZone = .current) -> String`
  - `StatusFormat.logLine(_ entry: LogEntry, timeZone: TimeZone = .current) -> String`
  - `AgentViewModel.logs: [LogEntry]`

- [ ] **Step 1: 写失败的格式化测试**

```swift
func testBytesMatchGoFormat() {
    XCTAssertEqual(StatusFormat.bytes(0), "0 B")
    XCTAssertEqual(StatusFormat.bytes(1023), "1023 B")
    XCTAssertEqual(StatusFormat.bytes(1024), "1.0 KiB")
    XCTAssertEqual(StatusFormat.bytes(1_572_864), "1.5 MiB")
}

func testLogLineFormat() {
    let date = Date(timeIntervalSince1970: 0)
    let utc = TimeZone(secondsFromGMT: 0)!
    XCTAssertEqual(StatusFormat.logLine(LogEntry(date: date, level: .info, text: "hi"), timeZone: utc),
                   "00:00:00  hi")
    XCTAssertEqual(StatusFormat.logLine(LogEntry(date: date, level: .warn, text: "hi"), timeZone: utc),
                   "00:00:00  警告  hi")
    XCTAssertEqual(StatusFormat.logLine(LogEntry(date: date, level: .error, text: "hi"), timeZone: utc),
                   "00:00:00  错误  hi")
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd agent/mac && xcodegen generate && xcodebuild -project AgentMac.xcodeproj -scheme AgentMacApp -derivedDataPath /tmp/agentmac-tests test`
Expected: FAIL，`logLine` 未定义 / bytes 不匹配

- [ ] **Step 3: 实现 StatusFormat、ViewModel、面板**

`StatusFormat` 用 1024 进制与 1 位小数；`logTime` 用 `HH:mm:ss`、`en_US_POSIX`；`logLine` 拼接级别标签。`AgentViewModel.logs` 改 `[LogEntry]`，比较仍用 `!=`。`StatusPanelView`：
- 头部机器名旁显示 `版本 \(AgentVersion.value)`（`import AdaProtocol`）。
- 新增配置路径行（按钮上方，`textSelection(.enabled)`）。
- `status.lastError` 非空且 `runtimeError == nil` 时用错误横幅。
- 日志行用 `StatusFormat.logLine`，`error` 红、`warn` 橙、`info` 次要色。
- 面板高度调到 520。

`agent/mac/project.yml` 给 `AgentMacUI` 增加 `- package: AdaCore product: AdaProtocol`。

- [ ] **Step 4: 运行测试确认通过**

Run: `cd agent/mac && xcodegen generate && xcodebuild -project AgentMac.xcodeproj -scheme AgentMacApp -derivedDataPath /tmp/agentmac-tests test`
Expected: 全部 PASS

- [ ] **Step 5: 提交**

```bash
git add agent/mac/Sources/AgentMacUI/StatusFormat.swift agent/mac/Sources/AgentMacUI/AgentViewModel.swift agent/mac/Sources/AgentMacUI/StatusPanelView.swift agent/mac/project.yml agent/mac/Tests/AgentMacUITests/StatusFormatTests.swift
git commit -m "feat(agent-mac): 版本/配置/最后错误与日志时间"
```

---

### Task 9: 全量验证与真机清单

**Files:** 无代码改动；仅验证与记录。

- [ ] **Step 1: Go 全量门槛**

```bash
gofmt -l .
go vet ./...
go test -race ./...
GOOS=windows GOARCH=amd64 go build -o /tmp/agent-win.exe ./agent/win
GOOS=linux GOARCH=amd64 go build -o /tmp/agent-linux ./agent/linux
```

Expected: `gofmt -l .` 无输出；其余全部成功。

- [ ] **Step 2: Swift 与互操作门槛**

```bash
cd AdaCore && swift test
cd ../agent/mac && xcodegen generate && xcodebuild -project AgentMac.xcodeproj -scheme AgentMacApp -derivedDataPath /tmp/agentmac-tests test
cd ../.. && ./scripts/build-agent-mac.sh
go test -tags interop ./relay -run TestSwiftInterop -v
```

Expected: 全部 PASS；`build-agent-mac.sh` 输出 `built:`。

- [ ] **Step 3: 手工验收清单（记录到交付说明，不改代码）**

- macOS：打开 `build/agent-mac/Build/Products/Release/agent-mac.app`，确认面板显示版本、配置路径、日志时间/颜色；断开 relay 后出现错误横幅，恢复后横幅消失。
- Windows 真机：确认四行状态、日志时间/级别、`重新加载配置` 按钮在改配置后能重连；关窗退出无残留。
- Linux：`./agent-linux` 确认固定状态栏、滚动/跟随/帮助；`q` 退出后无残留进程。

- [ ] **Step 4: 提交验证记录（如有 README/交付说明改动）**

```bash
git add README.md docs/
git commit -m "docs: 三端 agent 终端升级验证"
```

若没有文档改动，跳过本步。

---

## Self-Review

- **Spec coverage:** 设计 §5.1→Task 1；§5.2→Task 2；§5.3→Task 2/8；§5.4→Task 3/4；§5.5→Task 5/6；§5.6→Task 7/8；§5.7 并发约束→Task 1/5；§6 测试→各任务 + Task 9；§7 风险→Review Focus 与 Task 9 手工清单。无缺口。
- **Step scan:** 每个任务以失败测试开始、以可运行验证与提交结束；未定义函数名均落在同任务或前序任务的 Interfaces 中。
- **Type consistency:** Go `LogEntry`/`LogLevel`/`FormatBytes`/`FormatLogLine`/`Status.LastError` 与 Swift `LogEntry`/`LogLevel`/`StatusFormat.logLine` 在各任务中命名一致；`agentHost` 仅在 Task 5/6 使用。
- **Review Focus:** 六个高风险点分别由 Task 1（流量/LastError）、Task 2（时间戳）、Task 3（暂停/CJK）、Task 5（重载竞态）、Task 7（Swift lastError）测试覆盖。
- **Proportion:** 计划按任务给签名与关键断言，未逐行抄写实现；UI 坐标/色值留给实现者。
