# 三端 agent 终端界面统一升级 — 设计

日期：2026-11-28
状态：待批准
范围：`internal/agent`、`agent/linux`、`agent/win`、`agent/mac`、`AdaCore`（LogQueue 与状态相关）

## 1. 意图与背景

三端 agent（agent-linux / agent-win / agent-mac）目前的"终端"信息量与呈现方式不一致：

- Go 两端没有流量统计；macOS 有 ↑↓ 流量（`CountingTransport`）。
- Linux TUI 把状态行和日志放在同一屏，日志一多就把状态顶走；不能回看、暂停；纯文本无颜色；没有机器名、版本、流量。
- Windows 窗口只有两行状态 + 只读日志窗；无流量；机器名只在标题；没有"重新加载配置"。
- macOS 菜单栏信息最全，但日志无时间戳/级别，版本与配置路径不可见。
- 文案不统一：「本地接入: n 台客户端」vs「已接入（n）」。

本次目标是把三端终端统一到同一组信息与同一套语义，并让 Linux TUI 具备可用的日志浏览体验。

## 2. 目标 / 非目标

**目标**

1. Go 核心补齐流量统计与结构化日志（时间、级别），三端共享同一状态/日志模型。
2. 三端终端展示同一组字段：机器名、版本、中转连接状态、本地接入、流量、最后错误、日志（带时间与级别）。
3. Linux TUI 重做为"固定状态栏 + 独立日志视口 + 跟随/暂停/滚动/帮助"。
4. Windows 窗口补齐流量、版本、配置重载与日志级别/时间戳。
5. macOS 菜单栏补齐版本、配置路径、日志时间戳/级别，并展示 `lastError`。
6. 文案与格式化统一（接入数、流量单位、状态词）。

**非目标**

- 不改协议、不加 PTY、不加新 MCP 工具。
- 不改 relay 与 AdaLocal。
- 不做日志落盘（Windows 现有日志文件保留并沿用新格式；Linux/macOS 仍只在内存）。
- 不做 headless/无 TUI 模式（作为后续候选：Linux systemd 无 TTY 场景）。
- 不改托盘/后台驻留行为，不改退出语义。

## 3. 约束

- 协议 v1 冻结：不得引入新帧、新事件、新通道类型。
- 远端 agent 零安装：只换便携二进制/应用。
- Go 1.27；Bubble Tea v1.3.10 已在依赖中；lipgloss v1.1.0 已在模块图中（indirect），本次提升为直接依赖，不新增下载。
- Swift 5 / macOS 14；AgentMacUI 是静态库 target，测试走 `AgentMacUITests`。
- Windows 侧无法在本机真机验证，只能交叉编译 + 共享逻辑单测，GUI 需真机复核。

## 4. 方案与取舍

- **A（选中）统一状态模型 + 三端原生升级**：核心补流量与结构化日志，三端各自用原生控件/样式呈现同一组字段。收益是三端信息真统一，代价是跨 core + 三端改动。
- B 只重做 Linux TUI：收益最快，但另外两端信息仍不一致，核心缺口（流量/结构化日志）还在。
- C 最小增强：只补字段不动布局，Linux 日志吞状态栏、不可滚动的问题保留。

选 A：用户已确认。

## 5. 设计

### 5.1 核心状态模型（Go）

`internal/agent.Status` 增加：

```go
type Status struct {
    State         RelayState
    RetryIn       time.Duration
    AttachedCount int
    FatalErr      string
    LastError     string // 最近一次非致命错误；注册成功后清空
    BytesIn       int64  // 从 relay 收到的字节；Agent 实例生命周期内累计
    BytesOut      int64  // 发给 relay 的字节
}
```

- 方向语义与 Swift `TrafficStats` 一致：`In = receive`，`Out = send`。
- 计数下沉到 `proto.Transport` 包装层：新增 `countingTransport`（`Send` 成功后累加 `len(frame)`，`Recv` 返回 `len(bytes) > 0` 时累加），由 `agent.Run` 用 `countingDialer(base Dialer, stats *trafficStats)` 包装每次拨号。`Agent` 持有计数器，重连不清零；重载配置会新建 Agent 实例，计数归零（macOS 现状相同，三端一致）。
- `LastError` 生命周期：连接失败、会话断开、tcp-forward 拨号失败等非致命错误写入；注册成功（`StateConnected`）时清空。致命错误仍只走 `FatalErr`（中转连接行展示），避免两处重复。
- `Agent` 不新增对外 API 之外的东西；`Status()` 在锁内取计数器快照（计数器自身用 atomic 或独立 mutex，避免与状态锁耦合）。

### 5.2 结构化日志（Go）

```go
type LogLevel int
const (
    LogInfo LogLevel = iota
    LogWarn
    LogError
)

type LogEntry struct {
    Time  time.Time
    Level LogLevel
    Text  string
}
```

- `LogQueue.Push(text)` 保持现有调用可用，等价于 `PushLevel(LogInfo, text)`。
- 新增 `PushLevel(level, text)`；入队时打 `time.Now()`。
- `DrainAll() []LogEntry`；空队列仍返回 nil 且零分配（现有测试约束保留）。
- 级别归属：
  - `连接失败`、`会话断开` → Warn
  - `tcp-forward 拨号失败`、致命错误（`markStopped` 时补一条日志）→ Error
  - 其余（状态、已连接、客户端接入/断开、配置路径）→ Info
- 现有 `status_test.go` / `agent_test.go` 按新类型调整断言。

### 5.3 格式化与文案（Go 共享）

新增 `internal/agent/format.go`（供 linux/win 两个 main 使用，可单测）：

- `FormatBytes(n int64) string`：B / KiB / MiB / GiB，KiB 起保留 1 位小数。
- `FormatAttached(n int) string`：`未接入` / `已接入（n）`。
- `LevelLabel(l LogLevel) string`：空串 / `警告` / `错误`。
- `FormatLogLine(e LogEntry) string`：`HH:MM:SS  警告 文本`（无级别时不留空档）。

macOS 的 `StatusFormat.bytes` 改为与 Go 完全一致的格式（`0 B` / `1.0 KiB` / `1.5 MiB`），不再使用本地化 `ByteCountFormatter`，并补精确值测试；三端流量文本必须逐字节一致。

状态词沿用现有：连接中 / 已连接 / 重连中（Xs 后重试）/ 已停止。

### 5.4 Linux TUI（agent/linux）

布局（固定头 + 视口 + 固定脚）：

```
agent-linux dev — web-server                         配置: /path/agent-linux.json
中转连接: 已连接        本地接入: 已接入（1）        流量: ↑1.2 KiB  ↓3.4 KiB
最后错误: 连接失败: ...（仅 LastError 非空时显示，占一行）
────────────────────────────────────────────────────────────────────────
14:22:01  状态: 已连接
14:22:03  客户端接入: c-abc
14:22:09  警告  连接失败: ...
────────────────────────────────────────────────────────────────────────
↑↓/PgUp/PgDn 滚动 · f 跟随: 开 · ? 帮助 · q 退出
```

- 用 lipgloss 上色：状态绿/橙/灰，Error 红、Warn 黄、Info 默认，时间戳暗色。
- 日志视口高度 = 终端高度 − 头部/分隔/脚部；处理 `tea.WindowSizeMsg`。
- 自行实现轻量视口（不引入 bubbles）：保存日志条目切片与 `scrollOffset`（距底部的条目数），只渲染可见条目。
- 跟随：默认开；向上滚动自动暂停跟随；`f` 切换；`G` 跳到底并恢复跟随；`g` 跳到最顶。暂停时脚部显示「已暂停 · n 条新日志」。
- 单条日志超宽时按行截断（保留行首 + `…`），不换行，保证滚动以"条目"为单位。
- 键位：`q`/`ctrl+c` 退出；`↑`/`k`、`↓`/`j`、`PgUp`/`PgDn`、`g`/`G`、`f`、`?`。
- `?` 展开/收起帮助面板（覆盖脚部，不改变视口高度语义）。
- 保持 250ms tick 拉取状态与日志；仅在日志/状态变化时重绘（现有 by-value 去重思路延伸到日志）。
- 日志上限沿用 1000 条。

### 5.5 Windows 窗口（agent/win）

- 窗口 760×520；标题保持 `agent-win — <machine>`。
- 状态区四行（第四行仅在 `LastError` 非空时显示文本）：
  1. `中转连接: …`
  2. `本地接入: …    流量: ↑… ↓…`
  3. `机器: <name>    版本: <version>`
  4. `最后错误: …`
- 日志 EDIT 下移并加高；每行格式 `HH:MM:SS  级别  文本`（级别只在 Warn/Error 出现）。
- 新增 `重新加载配置` 按钮（Win32 `BUTTON` + `WM_COMMAND`），与 macOS 行为对齐：停止旧 agent（有界 ≤2s）→ 重新读配置 → 启动新 agent。重载在后台 goroutine 执行，UI 线程只读快照，不阻塞消息循环。
- 为支持重载，把 main 里裸的 `ag`/`cancel`/`runDone` 收进带 mutex 的 `agentHost`：`Snapshot()`（状态 + DrainAll）、`Restart()`、`Stop()`。UI 的 `onTimer` 只调用 `Snapshot()`。
- 日志文件继续写入，时间与级别取自 `LogEntry`（不再用写入时刻的 `time.Now()`）。
- 初始化失败/配置错误仍在状态区与日志窗显示。

### 5.6 macOS 菜单栏（agent/mac、AdaCore）

- `AdaCore/LogQueue` 改为结构化：`LogEntry { date: Date, level: LogLevel, text: String }`；`append(_:)` 保留为 Info 快捷方式，新增 `append(level:_:)`。
- `Agent.swift` 的 8 处日志调用按 5.2 的级别归属调整（连接失败/断开 Warn、错误 Error、其余 Info）。
- `Agent.swift` 在注册成功后清空 `lastError`（与 AdaLocal 的 `RelayConnection` 行为一致），避免一次瞬时错误把红色横幅永久钉在面板上。
- `AgentViewModel.logs` 类型改为 `[LogEntry]`；面板每行显示 `HH:mm:ss` + 文本，Warn 橙、Error 红、Info 次要色。
- 面板新增：
  - 顶部副标题显示 `版本 <version>`（来自 AdaProtocol 的 `AgentVersion.value`；AgentMacUI 在 project.yml 增加 AdaProtocol 依赖）。
  - 底部（按钮上方）一行可选中文本显示配置路径。
  - `status.lastError` 非空且 `runtimeError` 为空时，用现有错误横幅展示（注册成功后 `lastError` 已被清空，横幅随之消失）。
- 流量保持现有 ↑↓ 展示，但改用统一的接入/状态文案（`已接入（n）`）。

### 5.7 并发与线程模型

- Go：`trafficStats` 用独立 mutex 或 atomic；`Status()` 先取状态锁快照、再取流量快照，不嵌套。
- Windows `agentHost`：所有字段受一把 mutex 保护；`Restart()` 只在后台 goroutine 调用；`onTimer`/`WM_COMMAND` 只做短操作与快照。
- Swift：`LogQueue` 继续用 NSLock；`AgentViewModel` 仍在 MainActor 上发布。

## 6. 测试与验证

**Go**

- `internal/agent`：流量计数（Send/Recv 成功才计数、失败不计）、Status 累计与跨重连不清零、`LastError` 写入与注册成功清空、LogQueue 时间/级别/容量/空 DrainAll 零分配、format 边界（1023/1024/1.5 MiB、n=0/1）。
- `agent/linux`：model 的 Update/View 测试——日志追加、跟随暂停/恢复、滚动边界、帮助开关、窗口尺寸变化后头部/视口行数正确、`LastError` 行出现/消失。
- `agent/win`：交叉编译 `GOOS=windows`；可测逻辑放 `internal/agent`（已覆盖）。
- 门槛：`go test -race ./...`、`go vet ./...`、`gofmt -l .`、`GOOS=windows`/`GOOS=linux` 构建。

**Swift**

- `AdaCore`：LogQueue 结构化条目、容量裁剪；`lastError` 注册成功清空；`swift test` 全绿。
- `AgentMacUITests`：StatusFormat 的接入文案/日志行格式/字节格式精确值；xcodebuild 测试全绿。
- Release 构建：`./scripts/build-agent-mac.sh`。

**互操作与回归**

- `go test -tags interop ./relay -run TestSwiftInterop`（协议零改动，确认回归）。
- 手工：macOS agent 面板目视（日志时间/颜色、版本、配置路径）；Windows 窗口需真机按新版清单复核（流量、重载、日志格式）。

## 7. 风险与未覆盖

- Windows 重载的并发与 Win32 消息处理无法本机真机验证；风险集中在 `agentHost` 与 `WM_COMMAND`，以共享逻辑单测 + 交叉编译 + 真机清单兜底。
- 终端极窄/极矮时布局退化；以截断与最小高度保护，测试覆盖尺寸边界。
- macOS 菜单栏固定高度增加两行后可能超出屏幕；保持 480pt 高度附近并压缩日志区，目视确认。
- lipgloss 由 indirect 提升为 direct 依赖，模块版本不变。

## 8. 留给实现者的空间

- 具体 lipgloss 色值与间距。
- Windows 控件的精确坐标与窗口尺寸微调。
- 视口内部数据结构（只要满足测试与行为约定）。
- 日志截断的具体宽度策略（按 rune 宽度或字节，需 CJK 安全）。
