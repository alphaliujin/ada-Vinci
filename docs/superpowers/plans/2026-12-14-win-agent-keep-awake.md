# Windows Agent 按需防锁屏/唤醒 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 为 Windows agent 增加按需 MCP 工具 `system_keep_awake`，在未锁屏时远程防止空闲休眠/自动锁屏并唤醒显示器，到期自动释放。

**Architecture:** Go `internal/execengine` 提供跨平台工具注册、参数校验与进程级状态机，Windows 用 `golang.org/x/sys/windows` 实现 Win32 后端（专用锁定 OS 线程持有执行状态、锁屏探测、空闲脉冲、鼠标输入）；非 Windows 返回明确不支持错误，macOS Swift agent 加同签名 stub。控制器与 AdaLocal 的静态工具目录同步加入第 11 个工具，直连 SSH 路径明确返回不支持。

**Tech Stack:** Go 1.27.5、`golang.org/x/sys/windows`、Swift 5/6（AdaCore、ADA-controller、AdaLocal）、XcodeGen。

**Spec:** `docs/superpowers/specs/2026-12-14-win-agent-keep-awake-design.md`

## Global Constraints

- 零安装：不安装服务/驱动/凭据提供程序，不创建用户，不放 `/opt`，不修改系统电源计划、屏保设置或注册表策略；不引入 cgo 或新第三方依赖。
- 工具名固定 `system_keep_awake`；`action` 必填枚举 `on | off | status | wake`；`durationSec` 可选整数，缺省 1800，合法范围 `1..86400`，非法返回 `-32602`。
- 返回状态固定为 `{"enabled":bool,"locked":bool,"expiresAt":RFC3339|null,"remainingSec":int}`；`remainingSec` 向上取整，未开启时为 0。
- 仅 `Default` 输入桌面判定为未锁屏；打开失败或桌面名非 `Default` 一律按已锁屏处理；锁屏时 `on`/`wake` 返回 `-32603` 且绝不发送输入或启动会话，`off` 仍幂等成功。
- 执行状态必须由 `runtime.LockOSThread()` 的专用 goroutine 持有 `SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED)`，停止/到期/进程退出时清除；不得用键盘事件重置空闲。
- 会话每 5 秒检查：锁屏则自动停止会话；空闲 ≥ 20 秒才发送最小鼠标输入（相对移动 +1/-1 并复位光标）；`on`/`wake` 立即脉冲一次。
- 控制器与 AdaLocal 静态工具目录为 11 个工具，`system_keep_awake` 追加在 `system_info` 之后且 `machine` 为必填首参；非 Windows agent 与直连 SSH 返回明确“仅 Windows agent 支持”错误。
- 不保存/传输 Windows 密码或令牌；不尝试解锁已锁屏桌面；不新增敏感日志。
- 每个任务先写失败测试，再实现，所涉测试通过后单独提交；完成后运行全量测试与 Windows 交叉编译检查。

## Review Focus

- **保持唤醒期间发生锁屏**：会话必须自动停止并释放执行状态，后续 `status` 为 `enabled=false, locked=true`，且不再发送输入脉冲。→ Task 1。
- **空闲 tick 32 位回绕（约 49 天）**：`GetLastInputInfo.dwTime` 与当前 tick 跨回绕时须得到正确的小空闲时长，不能误判为超长空闲而持续抖动光标。→ Task 1。
- **多 exec 通道并发 `on`/`off`/`status`**：同一 agent 进程共享同一控制器，`-race` 无竞态；已开启时再 `on` 只续期，不重复创建执行状态线程。→ Task 1。
- **`on`/`wake` 遇到 Win32 输入发送或执行状态启动失败**：不得留下 `enabled=true` 的半会话，返回 `-32603`，后续 `status` 保持未开启。→ Task 1。
- **锁屏状态下调用**：`on`/`wake` 不发送输入、不启动会话并返回明确锁屏错误；`off` 幂等成功。→ Task 1。

---

### Task 0: 提交已批准的设计文档与计划

**Files:**
- Create: `docs/superpowers/specs/2026-12-14-win-agent-keep-awake-design.md`（已存在）
- Create: `docs/superpowers/plans/2026-12-14-win-agent-keep-awake.md`（本文件）

**Interfaces:**
- Consumes: 无
- Produces: 已评审的 spec 与 plan 进入仓库，后续任务引用它们。

- [ ] **Step 1: 提交设计与计划文档**

```bash
git add docs/superpowers/specs/2026-12-14-win-agent-keep-awake-design.md docs/superpowers/plans/2026-12-14-win-agent-keep-awake.md
git commit -m "docs: 增加 Windows agent 按需防锁屏与唤醒设计与计划"
```

---

### Task 1: Go execengine `system_keep_awake` 状态机与工具契约

**Files:**
- Create: `internal/execengine/tools_awake.go`
- Create: `internal/execengine/awake_other.go`（`//go:build !windows`）
- Create: `internal/execengine/awake_windows.go`（先放 unsupported 占位，Task 2 替换）
- Modify: `internal/execengine/engine.go`（`Options` 增加包内 `keepAwake` 字段，`withDefaults` 填默认控制器）
- Test: `internal/execengine/tools_awake_test.go`

**Interfaces:**
- Consumes: 现有 `registerTool`、`engine`、`rpcError`、`startEngine`、`DefaultOptions`
- Produces:
  - 常量 `keepAwakeDefaultDuration = 30 * time.Minute`、`keepAwakeMaxDuration = 24 * time.Hour`、`keepAwakePollInterval = 5 * time.Second`、`keepAwakeIdleThreshold = 20 * time.Second`
  - 错误 `errKeepAwakeUnsupported`（`"system_keep_awake 仅 Windows agent 支持"`）、`errKeepAwakeLocked`（`"当前已锁屏，无法远程解锁或唤醒；请先在主机上解锁"`）
  - 后端接口：
    ```go
    type keepAwakeBackend interface {
        Supported() bool
        Locked() bool
        Pulse() error
        Idle() (time.Duration, error)
        EnterExecutionState() error
        LeaveExecutionState()
    }
    ```
  - `func newPlatformKeepAwakeBackend() keepAwakeBackend`（`awake_other.go` / `awake_windows.go` 各一份，Task 1 两端都返回 unsupported）
  - `type keepAwakeStatus struct { Enabled bool `json:"enabled"`; Locked bool `json:"locked"`; ExpiresAt *string `json:"expiresAt"`; RemainingSec int `json:"remainingSec"` }`
  - `func newKeepAwakeController(backend keepAwakeBackend) *keepAwakeController`
  - 控制器方法：`on(duration time.Duration) (keepAwakeStatus, error)`、`off() (keepAwakeStatus, error)`、`status() (keepAwakeStatus, error)`、`wake() (keepAwakeStatus, error)`
  - 控制器字段：`pollEvery`、`idleThreshold`（测试可缩短）、`mu`、`active`；会话 goroutine 调用 `runtime.LockOSThread()` 后调用 `EnterExecutionState`，退出前 `LeaveExecutionState`
  - 纯函数 `idleFromTicks(lastInput, now uint32) time.Duration`、`desktopNameIsUnlocked(name string) bool`
  - 包级单例 `defaultKeepAwake = newKeepAwakeController(newPlatformKeepAwakeBackend())`；`Options` 增加未导出字段 `keepAwake *keepAwakeController`；`withDefaults()` 为 nil 时赋 `defaultKeepAwake`
  - 工具注册 schema：`{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["on","off","status","wake"]},"durationSec":{"type":"integer","minimum":1,"maximum":86400,"default":1800}}}`；结果 JSON 经 `tools/call` 返回 `keepAwakeStatus`

- [ ] **Step 1: 写失败测试**

在 `tools_awake_test.go` 中写一个并发安全的假后端（记录 `locked`、`idle`、`pulseErr`、`enterErr`、`pulses`、`enters`、`leaves`，支持事件 channel/轮询等待）和以下用例：

- `TestKeepAwakeRegisteredAndListed`：`Tools()` 含 `system_keep_awake`；`tools/list` 返回的该工具 schema 含 `action` 枚举 `["on","off","status","wake"]` 与 `durationSec` 默认 1800/范围 1..86400。
- `TestKeepAwakeInvalidArgs`：`action` 缺失/为空/`"nope"`、`durationSec` 为 `0`、`86401`、`"60"`、`1.5` 均返回 `-32602`，且不调用假后端任何方法；非 `on` 动作带非法 `durationSec` 同样 `-32602`。
- `TestKeepAwakeActionContract`：用假后端（`locked=false`）经 `tools/call`：
  - `status` 初始 `enabled=false, locked=false, expiresAt=null, remainingSec=0`。
  - `on`（durationSec=60）返回 `enabled=true, locked=false, expiresAt` 非空且可被 `time.Parse(time.RFC3339)` 解析、`remainingSec == 60`；`enters == 1`、`pulses >= 1`。
  - 再次 `on`（durationSec=120）`enters` 仍为 1，`remainingSec` 约 120 且 `expiresAt` 晚于第一次。
  - `wake` 增加脉冲计数但不改变 `enabled`/`expiresAt`。
  - `off` 返回 `enabled=false, expiresAt=null, remainingSec=0`，重复 `off` 幂等，`leaves >= 1`。
- `TestKeepAwakeDefaultDuration`：`on` 省略 `durationSec` 返回 `remainingSec == 1800`。
- `TestKeepAwakeExpiryAutoStops`：把 `ctrl.pollEvery` 设为 5ms，`on(30*time.Millisecond)`；等待 ≤2s 后 `status.enabled == false`、`leaves == 1`、`expiresAt == null`。
- `TestKeepAwakePeriodicIdlePulse`：`pollEvery=5ms`、`idleThreshold=20ms`；假后端 idle 始终 ≥ 阈值，`on(200*time.Millisecond)` 后等待至 `pulses >= 2`；把 idle 改为 0 后脉冲计数不再增长；`on` 自身立即脉冲一次。
- `TestKeepAwakeActiveLockStopsSession`：先 `on`（未锁屏），把假后端 `locked` 置 true；等待后 `status.enabled == false, status.locked == true`、`leaves == 1`，且锁屏后脉冲不再增加。
- `TestKeepAwakeLockedRefusesOnAndWake`：假后端 `locked=true`：`status` 返回 `locked=true, enabled=false`；`on(60s)` 与 `wake` 返回 `-32603` 且消息包含“已锁屏”；`enters == 0`、`pulses == 0`；`off` 正常返回未开启。
- `TestKeepAwakePulseAndEnterErrors`：假后端 `pulseErr != nil` 时 `on`/`wake` 返回 `-32603`、`enters == 0`、状态保持未开启；假后端 `enterErr != nil` 时 `on` 返回 `-32603`、`enabled=false`、`leaves == 0`（未成功进入不留清理假象）。
- `TestKeepAwakeConcurrentSharedController`：两个 `startEngine` 连接共用同一 `Options{keepAwake: ctrl}.withDefaults()`；连接 A `on(60s)` 后连接 B `status` 看到 `enabled=true`；并发 goroutine 交错调用 `on/off/status`，最后 `off` 后状态未开启；用 `go test -race ./internal/execengine` 验证无竞态。
- `TestKeepAwakeUnsupportedBackend`：用 `newPlatformKeepAwakeBackend()` 构造控制器（macOS 上为不支持后端），`on/off/status/wake` 均返回 `-32603` 且消息含“仅 Windows agent 支持”；用 `DefaultOptions()` 起 engine 调用同样失败。
- `TestKeepAwakeHelpers`：`idleFromTicks(0xFFFFFF00, 0x00000100) == 512*time.Millisecond`；`idleFromTicks(100, 100) == 0`；`desktopNameIsUnlocked("Default") == true`、`desktopNameIsUnlocked("default") == true`、`desktopNameIsUnlocked("Winlogon") == false`、空串 false。

Run: `go test ./internal/execengine -run 'TestKeepAwake' -v`
Expected: FAIL（类型/函数不存在）。

- [ ] **Step 2: 实现工具注册、参数校验与状态机**

在 `tools_awake.go` 中注册工具；`keepAwakeTool` 解析参数：action 必须为四枚举之一，`durationSec` 若存在必须整数且 1..86400，否则 `-32602`；缺省 1800 秒。调用控制器后将 `errKeepAwakeUnsupported`/`errKeepAwakeLocked` 映射为 `-32603` 对应文案，其余错误为 `-32603` 前缀“保持唤醒失败: ”。控制器 `on` 先检查 supported、锁屏、发送一次脉冲，再启动/续期会话；`off` 取消会话并等待退出；`status` 不改变状态；`wake` 只脉冲。会话 goroutine 持锁 OS 线程，`EnterExecutionState` 成功后才 `ready` 通知 `on`；按 `pollEvery` 先查锁屏（锁屏则退出会话），再查 `Idle` 是否 ≥ `idleThreshold` 并脉冲；到期自动退出；无论何种退出路径都 `LeaveExecutionState` 并清理 `active`（避免已停止会话被 `on` 误续期）。到期时间用 mutex 保护；返回 `expiresAt` 用 UTC `time.RFC3339`，`remainingSec` 向上取整且至少 1。

在 `awake_other.go` 实现不支持的 `newPlatformKeepAwakeBackend`；在 `awake_windows.go` 暂时同样返回不支持后端（Task 2 替换）。`engine.go` 的 `Options` 增加 `keepAwake *keepAwakeController` 并在 `withDefaults()` 填入 `defaultKeepAwake`。

- [ ] **Step 3: 运行测试（含 race）**

Run: `go test -race ./internal/execengine -run 'TestKeepAwake' -v`
Expected: 所有 `TestKeepAwake*` PASS。

- [ ] **Step 4: 提交**

```bash
gofmt -w internal/execengine/tools_awake.go internal/execengine/tools_awake_test.go internal/execengine/awake_other.go internal/execengine/awake_windows.go
git add internal/execengine/tools_awake.go internal/execengine/tools_awake_test.go internal/execengine/awake_other.go internal/execengine/awake_windows.go internal/execengine/engine.go
git commit -m "feat(agent): 增加 system_keep_awake 工具与跨平台状态机"
```

---

### Task 2: Windows Win32 保持唤醒后端

**Files:**
- Modify: `internal/execengine/awake_windows.go`
- Test: `internal/execengine/awake_windows_test.go`（`//go:build windows`）

**Interfaces:**
- Consumes: Task 1 的 `keepAwakeBackend`、`idleFromTicks`、`desktopNameIsUnlocked`
- Produces: `newPlatformKeepAwakeBackend()` 在 Windows 返回 `win32KeepAwakeBackend`，`Supported() == true`；实现 `Locked`、`Pulse`、`Idle`、`EnterExecutionState`、`LeaveExecutionState`

- [ ] **Step 1: 写 Windows 侧测试（仅 Windows 运行，macOS 随 package 交叉编译）**

`awake_windows_test.go`（`//go:build windows`）断言：
- `newPlatformKeepAwakeBackend().Supported() == true`；
- `Idle()` 返回非负时长且无错误（不要求精确值）；
- `Locked()` 在测试环境未锁屏桌面返回 false（真机验收时验证）。

Run（macOS 只能编译）：`GOOS=windows GOARCH=amd64 go test -c ./internal/execengine -o /tmp/execengine-win.test.exe`
Expected: 在本地实现前由于 `Supported()` 仍为 false 测试内容尚未满足；编译通过（测试在 Windows 执行时失败，Task 2 后通过）。

- [ ] **Step 2: 替换 `awake_windows.go` 为真实 Win32 后端**

通过 `windows.NewLazySystemDLL` + `NewProc` 调用（不引入 cgo）：
- `kernel32.SetThreadExecutionState`：`EnterExecutionState` 调 `ES_CONTINUOUS|ES_SYSTEM_REQUIRED|ES_DISPLAY_REQUIRED`（`0x80000000|0x1|0x2`），返回 0 时报错；`LeaveExecutionState` 调 `ES_CONTINUOUS`。
- `user32.OpenInputDesktop` / `GetUserObjectInformationW` / `CloseDesktop`：`Locked()` 取当前输入桌面名（`UOI_NAME=2`），仅 `desktopNameIsUnlocked(name)` 为 true 时返回 false；打开失败、取名为空或关闭前异常一律返回 true（已锁屏/不可确认）。每次探测必须 `CloseDesktop`。
- `user32.GetLastInputInfo` + `kernel32.GetTickCount`：`Idle()` 返回 `idleFromTicks(info.dwTime, uint32(tick))`，调用失败返回 error。
- `user32.GetCursorPos` / `SendInput` / `SetCursorPos`：`Pulse()` 保存光标，构造两个 `MOUSEEVENTF_MOVE`（`0x0001`）鼠标 `INPUT` 事件（相对 +1 与 -1），`SendInput` 成功发送 2 条后若光标位置变化则 `SetCursorPos` 恢复原位；发送不足 2 条返回错误。`INPUT`/`MOUSEINPUT` 结构按 amd64 布局定义并保持 Go/Windows 对齐一致（调用后 `runtime.KeepAlive` 防 GC 提前回收）。
- `awake_windows.go` 保留 `//go:build windows`；确保 `go vet` 不产生 unsafe 误用警告。

- [ ] **Step 3: 交叉编译验证与 macOS 回归**

Run: `GOOS=windows GOARCH=amd64 go build ./... && GOOS=windows GOARCH=amd64 go test -c ./internal/execengine -o /tmp/execengine-win.test.exe && rm -f /tmp/execengine-win.test.exe`
Expected: 全部成功。
Run: `go test -race ./internal/execengine`
Expected: PASS（macOS 使用 `awake_other.go`）。

- [ ] **Step 4: 提交**

```bash
gofmt -w internal/execengine/awake_windows.go internal/execengine/awake_windows_test.go
git add internal/execengine/awake_windows.go internal/execengine/awake_windows_test.go
git commit -m "feat(agent): 实现 Windows 保持唤醒 Win32 后端"
```

---

### Task 3: macOS AgentMac 添加同签名不支持 stub

**Files:**
- Modify: `AdaCore/Sources/AgentMac/Tools/SysTools.swift`
- Test: `AdaCore/Tests/AgentMacTests/SysToolsTests.swift`

**Interfaces:**
- Consumes: `ToolRegistry`、`Tool`、`RPCError`（现有）
- Produces: macOS agent `tools/list` 含 `system_keep_awake`，schema 为 `{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["on","off","status","wake"]},"durationSec":{"type":"integer","minimum":1,"maximum":86400,"default":1800}}}`；调用抛 `RPCError(code: -32603, message: "system_keep_awake 仅 Windows agent 支持")`

- [ ] **Step 1: 写失败测试**

在 `SysToolsTests` 增加：
- `testSystemKeepAwakeUnsupportedStub`：注册表含 `system_keep_awake`；用 `call("system_keep_awake", ["action": "status"], collector: FakeCollector())` 期望抛出 `RPCError`，`code == -32603`，消息包含“仅 Windows agent 支持”；再用 `["action": "on", "durationSec": 60]` 确认同样失败。

Run: `cd AdaCore && swift test --filter SysToolsTests`
Expected: FAIL（工具未注册，抛“no tool”）。

- [ ] **Step 2: 注册 stub 工具**

在 `registerSystemTools` 末尾注册 `system_keep_awake`，描述“保持 Windows 唤醒并防止自动锁屏（仅 Windows agent 支持）”，schema 按 Interfaces；闭包直接抛上错误。不新增平台逻辑。

- [ ] **Step 3: 运行测试**

Run: `cd AdaCore && swift test --filter SysToolsTests`
Expected: PASS；再跑 `cd AdaCore && swift test`
Expected: 全部 PASS。

- [ ] **Step 4: 提交**

```bash
git add AdaCore/Sources/AgentMac/Tools/SysTools.swift AdaCore/Tests/AgentMacTests/SysToolsTests.swift
git commit -m "feat(agent-mac): 增加 system_keep_awake 不支持 stub"
```

---

### Task 4: 控制器工具目录、直连拒绝、审批解释与界面展示

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerCore/MCP/ToolCatalog.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/DirectActionExplanation.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/ApprovedDirectActionService.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/Theme/ViewModifiers.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/Views/ToolCallCardView.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/{MCPServerTests,ClaudeArgumentsBuilderTests,DirectActionExplanationTests,DirectActionContractTests,DirectActionApprovalTests}.swift`
- Test: `ADA-controller/Tests/AdaControllerUIUnitTests/ToolDisplayNameTests.swift`（新建）

**Interfaces:**
- Consumes: Task 1 的工具契约；现有 `ToolCatalog.tools`、`DirectActionApproval.readOnlyTools`、`ApprovedDirectActionService.perform`、`ToolDisplayName.zh`
- Produces:
  - `ToolCatalog.tools` 第 11 项 `system_keep_awake`（位于 `system_info` 后，`machine` 必填首参，`action` 必填枚举，`durationSec` 范围 1..86400 默认 1800）
  - `DirectToolError.unsupportedTool(String)`，`errorDescription` 返回 `"\(tool) 仅 Windows agent 支持"`
  - `ApprovedDirectActionService.perform` 在机器存在校验之后、密码读取和平台探测之前，遇到 `system_keep_awake` 直接抛 `.unsupportedTool(action.tool)`，不发起 SSH
  - `DirectActionExplanation.explain` 对 `system_keep_awake` 按 action 返回中文解释（on/off/wake/status/未知）
  - `ToolDisplayName.zh` 返回 `"保持唤醒"`；`ToolCallCardView.iconName` 用中文分支 `case "保持唤醒": return "sun.max"`（注意其 switch 对象是中文 `displayName`）

- [ ] **Step 1: 写/更新失败测试**

- `MCPServerTests.testToolCatalogHasTenToolsWithRequiredMachineFirst` 改名为 `...ElevenTools...`：`count == 11`，名称数组末尾加 `system_keep_awake`，断言其 schema 的 `required == ["machine","action"]`、`action` 枚举和 `durationSec` 范围。
- `ClaudeArgumentsBuilderTests`：静态 `toolNames` 末尾加 `mcp__ada__system_keep_awake`；断言 `remoteToolNames.count == 11`、与 `toolNames` 相等；同步注释中的 10→11。
- 新建 `ToolDisplayNameTests.testSystemKeepAwakeDisplayName`：`ToolDisplayName.zh("mcp__ada__system_keep_awake") == "保持唤醒"` 且无前缀 `"system_keep_awake"` 也为 `"保持唤醒"`。
- `DirectActionExplanationTests.testSystemKeepAwakeExplainsActions`：`{"action":"on","durationSec":60}` 含“保持”/“60”；`off` 含“停止”；`wake` 含“唤醒”；`status` 含“状态”。
- `DirectActionContractTests.testSystemKeepAwakeUnsupportedOnDirectMachines`：`makeFixture(results: [])` 直接 `perform(fixture, tool: "system_keep_awake", arguments: ["action": "on"])`，期望 `DirectToolError.unsupportedTool("system_keep_awake")`，且 `fixture.runner.calls.isEmpty`（不发起平台探测/SSH）。
- `DirectActionApprovalTests`：`readOnlyTools` 精确集合保持 5 个不变；非只读循环加入 `"system_keep_awake"`，断言不会只读直通。

Run: `cd ADA-controller && xcodegen generate && xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp -destination 'platform=macOS' -only-testing:AdaControllerCoreTests -only-testing:AdaControllerUIUnitTests test`
Expected: FAIL（11 工具断言、新错误枚举/解释/展示名失败；`ToolDisplayNameTests` 需先加入工程由 xcodegen 扫描）。

- [ ] **Step 2: 实现控制器与 UI 改动**

按 Interfaces 修改五个源文件：`ToolCatalog` 追加 schema；`DirectToolError` 增加 `unsupportedTool` 及文案；`perform` 在 `machineProvider` 校验后立即拦截 `system_keep_awake`；`DirectActionExplanation` 增加分支；`ViewModifiers.ToolDisplayName` 增加 `"system_keep_awake" → "保持唤醒"`；`ToolCallCardView.iconName` 用中文展示名匹配 `"保持唤醒"` 返回 `"sun.max"`。不修改 `DirectActionApproval.readOnlyTools`。

- [ ] **Step 3: 运行控制器单元测试**

Run: `cd ADA-controller && xcodegen generate && xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp -destination 'platform=macOS' -only-testing:AdaControllerCoreTests -only-testing:AdaControllerUIUnitTests test`
Expected: PASS（AdaControllerCoreTests 与 AdaControllerUIUnitTests 全绿）。

- [ ] **Step 4: 提交**

```bash
git add ADA-controller/Sources/AdaControllerCore/MCP/ToolCatalog.swift ADA-controller/Sources/AdaControllerCore/Services/DirectActionExplanation.swift ADA-controller/Sources/AdaControllerCore/Services/ApprovedDirectActionService.swift ADA-controller/Sources/AdaControllerUI/Theme/ViewModifiers.swift ADA-controller/Sources/AdaControllerUI/Views/ToolCallCardView.swift ADA-controller/Tests/AdaControllerCoreTests/MCPServerTests.swift ADA-controller/Tests/AdaControllerCoreTests/ClaudeArgumentsBuilderTests.swift ADA-controller/Tests/AdaControllerCoreTests/DirectActionExplanationTests.swift ADA-controller/Tests/AdaControllerCoreTests/DirectActionContractTests.swift ADA-controller/Tests/AdaControllerCoreTests/DirectActionApprovalTests.swift ADA-controller/Tests/AdaControllerUIUnitTests/ToolDisplayNameTests.swift
git commit -m "feat(controller): 暴露 system_keep_awake 工具并完善直连拒绝与展示"
```

---

### Task 5: AdaLocal 工具目录同步

**Files:**
- Modify: `local/Sources/AdaLocalCore/ToolCatalog.swift`
- Test: `local/Tests/AdaLocalCoreTests/LocalMCPServerTests.swift`

**Interfaces:**
- Consumes: 与 Task 4 相同的第 11 个工具 schema 约定（必填首参 `machine`）
- Produces: AdaLocal `tools/list` 含 `system_keep_awake`，schema 与控制器一致

- [ ] **Step 1: 写失败测试**

更新 `LocalMCPServerTests.testToolCatalogHasTenToolsWithRequiredMachineFirst` 为 `...ElevenTools...`：`count == 11`，名称数组末尾加 `system_keep_awake`，并验证其 `required` 含 `machine` 首参、`action` 枚举 `["on","off","status","wake"]` 与 `durationSec` 范围。

Run: `cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -only-testing:AdaLocalCoreTests test`
Expected: FAIL（count 为 10 / 缺少工具）。

- [ ] **Step 2: 实现 ToolCatalog 追加**

在 `local/Sources/AdaLocalCore/ToolCatalog.swift` 的 `system_info` 后追加与控制器同 schema 的 `.init(name: "system_keep_awake", description: "保持 Windows 唤醒并防止自动锁屏（仅 Windows agent 支持）", schemaJSON: ...)`。

- [ ] **Step 3: 运行 AdaLocal 测试**

Run: `cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -only-testing:AdaLocalCoreTests test`
Expected: PASS。

- [ ] **Step 4: 提交**

```bash
git add local/Sources/AdaLocalCore/ToolCatalog.swift local/Tests/AdaLocalCoreTests/LocalMCPServerTests.swift
git commit -m "feat(local): ToolCatalog 增加 system_keep_awake"
```

---

### Task 6: 协议/README 文档与全量构建验证

**Files:**
- Modify: `protocol.md`（§10.1 追加 `system_keep_awake` 契约与平台/错误语义）
- Modify: `README.md`（工具数量 10→11、工具清单加入 `system_keep_awake`）
- Modify: `ADA-controller/README.md`（工具数量、工具清单、直连说明 10→11 并标注仅 Windows agent）

**Interfaces:**
- Consumes: Task 1–5 的最终实现与测试
- Produces: 文档与实现一致；全量构建/测试验证完成

- [ ] **Step 1: 更新文档**

`protocol.md` §10.1 增加：

```text
**system_keep_awake** `{"action":"on"|"off"|"status"|"wake","durationSec":int?}` → `{"enabled":bool,"locked":bool,"expiresAt":"RFC3339"|null,"remainingSec":int}`
- 仅 Windows agent 实现；非 Windows agent 与直连 SSH 返回 -32603“system_keep_awake 仅 Windows agent 支持”。
- `durationSec` 缺省 1800，合法 1..86400，非法参数返回 -32602。
- 仅输入桌面为 Default 时视为未锁屏；锁屏时 `on`/`wake` 返回 -32603 明确错误，绝不发送输入；`off` 仍幂等成功。
- `on` 自动到期（最长 24 小时）或检测到锁屏时自动释放执行状态；`wake` 不改变开启状态。
```

同步更新 `README.md` 与 `ADA-controller/README.md` 中所有“10 个工具/10 个远程工具”和工具清单，说明 `system_keep_awake` 仅 Windows agent 支持，直连 SSH 返回不支持。

- [ ] **Step 2: 运行全量 Go 与交叉编译验证**

Run:
```bash
go test -race ./...
go vet ./...
gofmt -l agent internal relay
GOOS=windows GOARCH=amd64 go build ./...
GOOS=windows GOARCH=amd64 go test -c ./internal/execengine -o /tmp/execengine-win.test.exe && rm -f /tmp/execengine-win.test.exe
```
Expected: `go test` 全 PASS、vet 无输出、gofmt 无输出、两条 Windows 命令成功。

- [ ] **Step 3: 运行全量 Swift 验证**

Run:
```bash
cd AdaCore && swift test
```
Expected: 全 PASS。

Run:
```bash
cd ADA-controller && xcodegen generate && xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp -destination 'platform=macOS' -only-testing:AdaControllerCoreTests -only-testing:AdaControllerUIUnitTests test
```
Expected: 全 PASS。

Run:
```bash
cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -only-testing:AdaLocalCoreTests test
```
Expected: 全 PASS。

- [ ] **Step 4: Windows 真机验收（需部署新版 agent-win.exe 后按 spec §7.3 执行）**

在 Windows 真机依次验证并记录结果：
1. `status` 初始 `enabled=false, locked=false`；
2. `on` 后临时把屏保/锁屏超时设为 1 分钟，等待超过阈值显示器不关闭、不锁屏；到期自动恢复 `enabled=false`；
3. 显示器关闭但未锁屏时 `wake` 能点亮显示器且不改变 `enabled`；
4. Win+L 锁屏后 `status` 报 `locked=true`，`on`/`wake` 返回明确错误，`off` 正常；
5. 退出 agent 后系统恢复正常休眠/锁屏策略。

若执行环境暂时没有可部署的 Windows 主机，跳过并明确记录“Windows 真机验收未执行”。

- [ ] **Step 5: 提交文档**

```bash
git add protocol.md README.md ADA-controller/README.md
git commit -m "docs: 说明 system_keep_awake 工具契约与平台支持"
```

---

## Self-Review

- **Spec coverage:** §3 工具契约/参数/结果/错误 → Task 1；§4.1–4.3 状态机/线程/脉冲 → Task 1 + Task 2；§4.4–4.5 测试注入与文件布局 → Task 1/2/3/4/5；§5 目录/展示/审批 → Task 4/5；§6 安全 → 全局约束与 Task 1/2/4；§7 测试与验收 → 各任务 + Task 6；§8 限制 → 文档与错误文案。
- **Step scan:** 每个实现步骤给出确切签名/行为/常量；测试步骤给出工具名、参数与断言；验证步骤给出命令与 Expected。
- **Type consistency:** 工具名 `system_keep_awake`、动作 `on|off|status|wake`、状态字段 `enabled/locked/expiresAt/remainingSec`、控制器方法 `on/off/status/wake`、后端方法 `Supported/Locked/Pulse/Idle/EnterExecutionState/LeaveExecutionState` 在 Task 1–6 一致；Swift 侧 `unsupportedTool`、`system_keep_awake` schema 一致。
- **Review Focus:** 五类失败模式分别在 Task 1 的 `TestKeepAwakeActiveLockStopsSession`、`TestKeepAwakeHelpers`、`TestKeepAwakeConcurrentSharedController`、`TestKeepAwakePulseAndEnterErrors`、`TestKeepAwakeLockedRefusesOnAndWake` 中钉住。
- **Proportion:** 计划以接口、测试断言和验证命令为主，未抄写实现函数体。
