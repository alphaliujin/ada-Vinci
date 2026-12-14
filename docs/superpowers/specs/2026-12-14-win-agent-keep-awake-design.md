# Windows Agent 按需防锁屏/唤醒设计

- 日期：2026-12-14
- 状态：待用户批准
- 关联：`protocol.md` §10.1、`internal/execengine`、`agent/win`、`ADA-controller`、`local`（AdaLocal）、`AdaCore/Sources/AgentMac`

## 1. 目标与非目标

### 目标

让 Windows agent 通过现有 exec 通道暴露一个按需工具 `system_keep_awake`，远程做两件事：

1. **防自动锁屏/防休眠**：在指定时长内保持系统与显示器唤醒，并在用户空闲时重置空闲计时，避免空闲屏保、空闲锁屏策略和显示器关闭。
2. **唤醒显示器**：在会话尚未锁屏时，发送一次最小输入脉冲唤醒关闭的显示器。

零安装前提不变：不安装服务/驱动/凭据提供程序，不创建用户，不修改系统电源或屏保策略，不保存密码，只依赖 `golang.org/x/sys/windows` 调用 Win32 API。

### 非目标

- 不提供真正的锁屏解锁：Winlogon 安全桌面不能被普通用户态进程解除；已锁屏时返回明确错误，不伪装成功。
- 不阻止用户主动锁屏（Win+L）、组策略强制锁屏、BitLocker 预启动锁屏或 RDP 断开后的锁屏。
- 不改变系统电源计划、屏保设置、注册表或安全策略。
- 不做常驻自动开启（不新增 `agent-win.json` 配置项）。
- 不在 macOS / Linux / 直连 SSH 主机上实现防锁屏能力；这些路径返回明确的“不支持”错误。
- 不新增第三方依赖，不引入 cgo。

## 2. 方案比较

### 方案 A：按需 MCP 工具（选定）

新增 `system_keep_awake` 工具，`action` 为 `on|off|status|wake`。`on` 在独立锁定 OS 线程的 goroutine 中持有
`SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED)`，并在用户空闲时通过
`SendInput` 发送最小鼠标位移（立即复位）来重置空闲计时；到期自动释放。`wake` 只发送一次输入脉冲。

- 优点：按需开启、自动过期；零安装；与现有远程工具/审批流程一致；不影响本机平时电源策略。
- 代价：需要扩展 `protocol.md`、Go `execengine`、控制器与 AdaLocal 的静态工具目录、工具展示/审批说明，以及 macOS agent 的不支持 stub。

### 方案 B：agent 启动后自动常开（未选）

在 `agent-win.json` 增加配置项，agent 启动即持续防锁屏。

- 优点：改动只在 win agent；重启后自动生效。
- 未选原因：机器持续不休眠/显示器常亮，功耗和干扰大；关闭需要改配置重载或退出 agent。

### 方案 C：跟随远程接入状态自动开启（未选）

根据 `AttachedCount > 0` 自动防锁屏。

- 未选原因：现有 attach 事件只在某条桥接通道存在期间出现（一次工具调用结束后即 detach），不能表示控制端持续在线；无法覆盖两次调用之间的空闲时间。

## 3. 工具契约

工具名：`system_keep_awake`。所有 agent 的 `tools/list` 都声明该工具，保持静态工具目录一致；只有 Windows agent 真正实现。

### 3.1 请求参数

```json
{
  "action": "on | off | status | wake",
  "durationSec": 1800
}
```

- `action` 必填，枚举 `on`、`off`、`status`、`wake`；缺失或其他值返回 `-32602`。
- `durationSec` 可选，仅 `on` 有意义：
  - 缺省 `1800`（30 分钟）；
  - 合法范围 `1..86400`（最长 24 小时），必须为整数；
  - 只要参数中出现且不是合法整数/范围，无论 action 是什么都返回 `-32602`。
- 控制器与 AdaLocal 暴露给 AI 的 schema 额外带必填首参数 `machine`（按 §10.2 约定由 helper 剥离），`required` 为 `["machine","action"]`。

### 3.2 返回结果

成功时统一返回当前状态对象：

```json
{
  "enabled": true,
  "locked": false,
  "expiresAt": "2026-12-14T12:30:00Z",
  "remainingSec": 1800
}
```

- `enabled`：是否正在防锁屏/防休眠。
- `locked`：输入桌面当前是否不属于 `Default`（即已锁屏/安全桌面或无法确认）。
- `expiresAt`：`enabled=true` 时为 UTC RFC3339 时间；否则为 `null`。
- `remainingSec`：`enabled=true` 时为剩余秒数向上取整（至少 1）；否则为 `0`。

### 3.3 动作语义

| action | 行为 |
|---|---|
| `on` | 若已锁屏返回错误；否则立即发送一次唤醒输入脉冲，启动或续期防锁屏会话。已开启时把到期时间重置为 `now + durationSec`，不重复创建线程。返回 `enabled=true`。 |
| `off` | 幂等停止当前会话并返回 `enabled=false`。锁屏状态下也允许调用。 |
| `status` | 只查询，不改变任何状态。可能返回 `locked=true`。 |
| `wake` | 若已锁屏返回错误；否则发送一次最小鼠标输入脉冲唤醒显示器，不改变已有防锁屏会话的开启/到期状态。 |

### 3.4 错误

沿用 `-32602`（参数错误）与 `-32603`（内部/状态错误），不新增错误码：

- `on` / `wake` 时处于锁屏：`-32603`，消息“当前已锁屏，无法远程解锁或唤醒；请先在主机上解锁”。
- 非 Windows agent 或直连 SSH 执行路径：`-32603`，消息“system_keep_awake 仅 Windows agent 支持”。
- Win32 API 调用失败：`-32603`，消息“开启/停止保持唤醒失败: …”（不包含用户敏感信息）。

## 4. 实现设计

### 4.1 进程级会话管理

- `execengine` 内维护一个进程级 `keepAwakeController`（互斥锁保护），供同一 agent 进程的所有 exec 通道共享；工具调用来自并发通道时 `on`/`off`/`status` 串行化。
- 控制器状态：`enabled`、`expiresAt`、当前会话句柄（停止通道 + 完成通道 + 代际号）。
- `on`：校验时长 → 探测是否锁屏 → 发送唤醒脉冲 → 启动会话（若已存在则只更新/重置到期时间，不重复创建）；失败不留下半启动状态。
- `off`：取消会话并等待其线程清理执行状态（有界等待），幂等。
- 到期：会话循环持有到期定时器，到期后自动释放 `SetThreadExecutionState` 并把 `enabled` 置 false；`status` 读取到已过期时也返回未开启。
- 会话线程运行期间周期性检查锁屏状态：一旦发现已锁屏，**自动停止会话**（释放执行状态，`enabled=false`），避免在锁屏界面继续强制点亮显示器；之后需本地解锁再重新调用 `on`。不注入输入到锁定后的安全桌面。
- agent 进程退出时线程结束，Windows 自动清除线程执行状态；无需额外持久化。

### 4.2 执行状态线程

- `SetThreadExecutionState` 的状态是**调用线程级**的：必须使用 `runtime.LockOSThread()` 的专用 goroutine 调用
  `SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED)`，并在整个会话期间保持存活；
- 停止/到期时在同一线程调用 `SetThreadExecutionState(ES_CONTINUOUS)` 清除状态后退出；即使清理调用失败，线程退出也会让系统清除该线程状态。
- 启动调用失败时向 `on` 返回错误并结束线程。

### 4.3 显示器唤醒与空闲重置

- 锁屏探测（`probeLocked`）：`OpenInputDesktop` 打开当前输入桌面，`GetUserObjectInformationW(UOI_NAME)` 取桌面名；仅当桌面名为 `Default` 时判定为未锁屏。打开失败或桌面名非 `Default` 都按已锁屏处理（宁可不发输入，也不向安全桌面注入输入）。每次探测后关闭桌面句柄。
- 输入脉冲（`pulseInput`）：仅未锁屏时执行：
  1. `GetCursorPos` 保存光标位置；
  2. `SendInput` 发送相对鼠标移动 (+1, 0) 与 (-1, 0)（两个 `INPUT` 鼠标事件）；
  3. 若光标位置有偏移，用 `SetCursorPos` 恢复原位。
  这会产生真实用户输入，重置 `GetLastInputInfo` 空闲计时并可唤醒关闭的显示器；不发送键盘事件，避免触发快捷键或输入法。
- 周期策略：会话线程每 **5 秒** 检查一次：
  - 锁屏探测为已锁屏 → 结束会话；
  - `GetLastInputInfo` 计算空闲时长（按 32 位 tick 差值处理）≥ **20 秒** → 发送一次输入脉冲；
  - 用户持续操作时空闲时长不断重置，不发送脉冲，不干扰光标。
- `on` 和 `wake` 时立即发送一次脉冲（先通过锁屏探测），用于唤醒已关闭但未锁屏的显示器。

### 4.4 可测试性

- 将 Win32 调用抽象为平台后端接口（探测锁屏、发送脉冲、查询空闲时长、启动/停止执行状态），状态机与动作语义放在跨平台代码中。
- `Options` 增加测试注入点（仅包内测试使用），允许用假后端、假时钟验证状态迁移、到期、锁屏自动停止、错误路径；测试不需要真实 Windows 桌面。
- Windows 实现放 `awake_windows.go`，非 Windows 放 `awake_other.go`（返回不支持错误），均通过 `golang.org/x/sys/windows` 或纯 Go 条件编译保持无 cgo。
- Windows 真机另跑验收清单（见 §7）。

### 4.5 文件布局

- 新增 `internal/execengine/tools_awake.go`：工具注册、参数校验、控制器状态机、后端接口、返回结构。
- 新增 `internal/execengine/awake_windows.go`：Win32 后端（执行状态线程、锁屏探测、输入脉冲、空闲查询）。
- 新增 `internal/execengine/awake_other.go`：非 Windows 后端，返回“仅 Windows agent 支持”。
- 修改 `internal/execengine/engine.go`：`Options` 增加包内测试注入点（不改变生产默认行为）。
- 新增 Go 测试 `internal/execengine/tools_awake_test.go` 及平台构建测试。
- 修改 `AdaCore/Sources/AgentMac/Tools/SysTools.swift`：注册同签名 stub 工具，调用返回不支持错误。
- 修改 `ADA-controller/Sources/AdaControllerCore/MCP/ToolCatalog.swift`、`local/Sources/AdaLocalCore/ToolCatalog.swift`：加入第 11 个工具定义及 `machine` 首参。
- 修改 `ADA-controller/Sources/AdaControllerCore/Services/DirectActionExplanation.swift`、`ADA-controller/Sources/AdaControllerCore/Services/ApprovedDirectActionService.swift`：解释文案与直连机器明确“不支持”错误（仍走既有审批门闩，不加入只读直通名单）。
- 修改 `ADA-controller/Sources/AdaControllerUI/Theme/ViewModifiers.swift`、`Views/ToolCallCardView.swift`：中文展示名“保持唤醒”与图标映射。
- 修改 `protocol.md` §10.1：补充工具请求/返回契约与平台语义。
- 修改对应测试：Go `internal/execengine`；Swift `AdaCore/Tests/AgentMacTests/SysToolsTests.swift`、`ADA-controller/Tests/AdaControllerCoreTests/{MCPServerTests,ClaudeArgumentsBuilderTests,DirectActionContractTests,DirectActionExplanationTests,DirectActionApprovalTests}.swift`、`local/Tests/AdaLocalCoreTests/LocalMCPServerTests.swift`。

## 5. 工具目录与展示影响

- 控制器与 AdaLocal 的 `ToolCatalog.tools` 从 10 个变成 11 个，顺序在 `system_info` 之后追加 `system_keep_awake`；`ClaudeArgumentsBuilder.remoteToolNames` 自动派生，相关数量/顺序断言同步更新。
- 工具描述明确标注“仅 Windows agent 支持”，避免模型在 Linux/macOS 主机上误用；非 Windows 调用得到明确错误而非未知工具。
- 直连 SSH（仅 Linux/macOS）执行器遇到该工具返回不支持错误；审批策略不变（不在 `readOnlyTools` 中，避免状态变更操作绕过审批）。
- `ToolDisplayName` 增加 `system_keep_awake` → “保持唤醒”；`ToolCallCardView.iconName` 当前 switch 的比较对象是 `displayName`（已是中文展示名），因此新图标分支需匹配“保持唤醒”，或把图标映射改为按原始短工具名匹配，避免写成 `case "system_keep_awake"` 永不命中。
- 不修改 `protocol.md` 的帧格式、通道类型或版本号；新增工具属于向后兼容扩展。

## 6. 安全性

- 工具只能由通过 relay 认证且拥有该机器可见性的控制端调用（沿用现有 exec 通道与机器 token 作用域）；不新增网络入口或本地端口。
- 不保存/传输任何 Windows 密码或令牌；不尝试解锁，不绕过安全桌面。
- 锁屏时拒绝发送输入；仅向 `Default` 桌面发送最小鼠标脉冲。
- 自动过期（默认 30 分钟、最长 24 小时）限制误留常亮的影响；进程退出自动清除状态。
- 所有错误消息不包含机器敏感信息；无新增日志或敏感输出。

## 7. 测试与验收

### 7.1 单元测试（开发机 macOS 可运行）

- 参数校验：`action` 必填/枚举；`durationSec` 缺省 1800、边界 1/86400、0/86401/非整数 → `-32602`；提供在非 `on` 动作时的非法值同样报错。
- 状态机：`status` 初始 `enabled=false, expiresAt=null, remainingSec=0`；`on` 后开启并返回剩余时间；重复 `on` 重置到期；`off` 幂等；到期自动关闭并调用停止执行状态；`wake` 不改变 `enabled`/到期。
- 锁屏：`status` 可返回 `locked=true`；`on`/`wake` 锁屏时返回 `-32603` 且不发送输入、不启动会话；活动中锁屏会自动停止会话；`off` 锁屏时仍可调用。
- 空闲脉冲：模拟空闲 ≥20 秒触发脉冲、活跃时不触发、每 5 秒检查节奏；`on`/`wake` 立即脉冲。
- 并发：多个 `Serve`/通道共享同一控制器，并发 `on`/`off`/`status` 无数据竞争（`go test -race`）。
- JSON-RPC：`tools/list` 在 Windows/非 Windows 构建均含 `system_keep_awake`；非 Windows 调用返回明确不支持错误；Windows 构建通过假后端验证工具调用契约。
- Swift：`ToolCatalog` 11 个工具、首参 `machine`；`ClaudeArgumentsBuilder` 11 个工具名；`SysToolsTests` 验证 macOS stub 返回不支持错误；控制器/AdaLocal 既有目录断言更新；审批/解释/直连错误路径测试。

### 7.2 构建检查

- `go test ./...`（macOS 本机，含 `-race`）全绿；`gofmt`/`go vet` 无问题。
- `GOOS=windows GOARCH=amd64 go build ./...` 通过，另用 `GOOS=windows go test -c ./internal/execengine` 验证 Windows 测试代码可编译。
- Swift 控制器与 AdaLocal 测试、AdaCore Swift 测试全绿（必要时 XcodeGen 重新生成工程）。

### 7.3 Windows 真机验收

1. Windows 真机运行新版 agent；从控制端/Claude 调用 `system_keep_awake` `status`：`enabled=false, locked=false`。
2. 调用 `on`（如 60 秒）：`enabled=true`、`remainingSec>0`；等待超过空闲锁屏阈值（测试时临时把屏保/锁屏超时调到 1 分钟）显示器不关闭、不进入锁屏；`status` 仍为 `enabled=true`。
3. 等待到期：`status` 变 `enabled=false`，之后机器按系统设置正常休眠/锁屏。
4. 让显示器关闭但会话未锁屏，调用 `wake`：显示器被唤醒；`status` 的 `enabled` 不变。
5. 主动 Win+L 锁屏后：`status` 返回 `locked=true`；`on`/`wake` 返回明确锁屏错误且不改变状态；`off` 可正常返回未开启。
6. 退出 agent 进程后，机器恢复按系统电源策略休眠/锁屏。

完成标准：上述单元测试、构建检查、真机验收全部通过，且无新增依赖/服务/安装步骤。

## 8. 已知限制与产品取舍

- **不能解锁已锁屏桌面**：这是 Windows 安全边界；若机器已锁屏，只能本地解锁后再使用。
- **空闲脉冲可能产生极小光标抖动**：仅在检测到空闲 ≥20 秒时发送 1 像素往返位移并复位；用户正在操作时不发送。
- **显示器保持点亮**：`ES_DISPLAY_REQUIRED` 防止关闭显示器，会增加一定功耗；默认 30 分钟、最长 24 小时自动过期。
- **策略优先级**：强制锁屏策略、Win+L、RDP 断开锁屏、睡眠/休眠由系统策略决定，工具只能阻止空闲触发，不能覆盖管理员策略。
- **平台范围**：仅 Windows agent 生效；macOS、Linux、直连 SSH 返回明确的“不支持”错误。
