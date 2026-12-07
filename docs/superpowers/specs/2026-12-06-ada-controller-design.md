# ADA-controller 设计文档

日期：2026-12-06
状态：待批准
范围：`/Users/alpha/codespace/ada-vinci/ADA-controller`（新建目录，不改动 AdaLocal 与 AdaCore 现有行为）

## 1. 意图与为什么

ada Vinci 已具备公网中继（relay.zaowu.team）、被控端 agent（Win/macOS/Linux）与本地 MCP 桥（AdaLocal）。但目前本地操作依赖终端、MCP 客户端或菜单栏工具，没有一个「打开即用、原生 macOS 体验」的控制端。

ADA-controller 是面向本项目的 macOS 控制端应用：

- 连接 ada-relay，展示中继与被控机器状态；
- 在界面内嵌 Claude Code CLI（作为子进程驱动，非终端仿真）；
- 用户用自然语言对话，Claude 通过 ada MCP 工具远程操控被控计算机；
- 纯 SwiftUI + 苹果原生 API，遵循 Human Interface Guidelines。

用户已确认的两个关键决策：

1. **内嵌形态**：原生聊天界面（CLI 的 stream-json 流式协议），不做 PTY 终端仿真。
2. **能力范围**：完整能力——Claude 既能操作远程被控机，也能使用本机工具（Bash/Read/Edit 等），权限通过原生确认框把关。

## 2. 目标 / 非目标 / 反目标

### 目标

- 一个 `.app`，双击即用：配置 relay 地址与 client token、维护机器名清单、发起对话。
- 对话流式呈现：助手文本增量渲染、工具调用卡片（参数与结果可展开）、思考过程可折叠、token/费用摘要。
- 远程工具齐全：exec / file_read / file_write / file_edit / file_list / file_stat / file_delete / process_list / process_kill / system_info（协议 v1 §10）。
- 被控机器在线状态与中继连接状态实时可见；断线自动重连。
- 本机工具的权限确认走原生 sheet，允许「本次允许 / 本会话总是允许 / 拒绝」。
- 会话可新建、保存、恢复（Claude session id 落盘，支持 `--resume`）。
- 完整交付：XcodeGen 工程、逐文件源码、构建/签名/公证脚本、分步指南、测试。

### 非目标（v1 不做）

- 端口转发管理界面（AdaLocal 已有；控制端专注对话与远程操作）。
- 机器自动发现（relay 管理面需要 admin 凭据；v1 用配置的机器清单 + 主动探活）。
- PTY 真终端 / ANSI 仿真 / 斜杠命令交互式补全。
- Mac App Store 上架、App Sandbox（需要 spawn 子进程与任意网络访问）。
- 多窗口并行多个活跃 Claude 会话（v1 同一时刻一个活跃会话，历史会话可恢复）。
- 移动端 / 云端版本。

### 反目标（即使能跑也算失败）

- 引入 Electron/Flutter 或任何付费第三方 SDK。
- 明文存储 token，或把凭据写进仓库。
- 静默绕过权限确认（除非用户显式选择「完全放开」模式）。
- Shell/进程调用未捕获异常导致崩溃。
- 界面照搬网页/跨端控件，破坏原生观感。

## 3. 约束

- macOS 14 Sonoma+，Universal（arm64 + x86_64），仅 Apple 原生框架（SwiftUI、AppKit、Foundation、Security、Network、OSLog、Metal 非必需）。
- 复用仓库内 AdaCore（AdaProtocol / AdaTransport / AdaClient）作为 relay 协议实现，不重写协议。
- 复用 AdaLocal 已验证的客户端核心设计（RelayConnection / MachineRouter / MachineSession / MCP server），复制为 ADA-controller 自有模块，避免跨工程依赖。
- 远端 agent 零安装约束不变；控制端只做 relay 客户端。
- 协议 v1 冻结：本应用不修改 protocol.md，不新增 relay 字段。

## 4. 方案选择（已与用户确认）

### 方案 A：原生聊天界面 + CLI stream-json（已选）

ADA-controller spawn `claude --print --input-format stream-json --output-format stream-json --verbose ...` 作为常驻子进程：stdin 写用户轮次，stdout 逐行读结构化事件（init / assistant / tool_use / tool_result / 流式增量 / result / tool_progress），SwiftUI 原生渲染。MCP 由随包附属的 `ada-mcp` helper 提供，Claude 通过 `--mcp-config` 加载。

- 优点：完全原生 UI 与 HIG；事件结构化、可测试；流式渲染稳定；无需终端仿真器；权限可编程。
- 代价：看不到原版 TUI 的斜杠命令等交互细节；依赖 CLI 的 headless 协议（2.1.x 已实测可用）。

### 方案 B：PTY 真终端（未选）

自研 ANSI/VT100 渲染器 + 伪终端运行交互式 CLI。能获得完整 TUI，但渲染复杂、Ink 重绘易碎、可访问性差、工作量数倍，且违背「原生控件」的目标。

### 方案 C：聊天 + 终端页（未选）

两套并存。功能最全但工作量最大，终端页仍受自研 ANSI 渲染限制；v1 价值不成比例。

## 5. 总体架构

```
┌────────────────────────── ADA-controller.app ──────────────────────────┐
│  AdaControllerApp   (入口、菜单、Info.plist、Assets)                    │
│  AdaControllerUI    (SwiftUI 视图 + AppState 编排)                      │
│  AdaControllerCore  (模型 / 服务 / 工具类 / 监控)                        │
│     ├─ RelayMonitorService ──► RelayConnection ──► relay (wss)          │
│     ├─ MachineRouter / MachineSession（探活与路由，供 helper 共用）       │
│     ├─ ClaudeProcessService ──► spawn claude (stream-json + 控制协议)    │
│     ├─ ControlChannel（can_use_tool 权限确认 / interrupt / set_model）   │
│     ├─ MCPConfigBuilder / ClaudeArgumentsBuilder / BinaryLocator        │
│     ├─ TranscriptStore / ConfigStore / SecretStore(Keychain) / LogStore │
│     └─ MCPServer（10 个远程工具）                                       │
│  Contents/Helpers/ada-mcp  (同一份 Core 编译出的 stdio MCP server)       │
└──────────────────────────────────────────────────────────────────────────┘
        │  AdaCore（仓库内 Swift Package：AdaProtocol/AdaTransport/AdaClient）
        ▼
   relay.zaowu.team ──► 被控 agent（win-pc 等）
```

进程与连接关系：

1. App 自身维持一条 relay **client** 连接，用于监控与探活。
2. `claude` 子进程由 App 启动；它再 spawn `ada-mcp` helper（stdio MCP）。
3. helper 维持独立的 relay client 连接，执行远程工具调用。
4. 权限确认与生成控制走 claude 的 **stdio 控制通道**：CLI 发出 `control_request`（`can_use_tool` / `interrupt` 回执等），App 弹原生 sheet 或发出中断，经 stdin 回 `control_response`。
5. 同一个 client token 允许多条 client 连接（已在生产验证：旧客户端与新客户端可同时在线）。

`★ 设计要点：两条 relay 连接是刻意的。监控连接负责 UI 状态，不被工具调用的长命令阻塞；helper 连接随 claude 生命周期生灭，崩溃隔离。`

## 6. 组件设计

### 6.1 模块划分（用户要求的「视图层、数据模型、工具类、监控服务分离」）

- **模型层** `AdaControllerCore/Models`：纯值类型，Codable/Sendable，无 UI、无 I/O。
- **服务层** `AdaControllerCore/Services`：relay 连接、监控、Claude 进程、控制通道、配置、密钥、会话存储、日志。actor 或 @MainActor，依赖注入，可测。
- **工具类** `AdaControllerCore/Utilities`：ProcessRunner、JSONLineCodec、格式化器、LocalNetwork。
- **MCP 层** `AdaControllerCore/MCP`：stdio JSON-RPC server、工具目录。
- **视图层** `AdaControllerUI`：SwiftUI 视图 + `AppState`（@MainActor ObservableObject）。视图不直接触碰进程/网络。
- **应用层** `AdaControllerApp`：@main、WindowGroup、Settings scene、菜单命令、Info.plist、Assets。

### 6.2 数据模型

```swift
struct AppConfig: Codable, Sendable {
    var relayURL: String              // 默认 wss://relay.zaowu.team
    var machines: [String]            // 被控机器路由名，如 "win-pc"
    var claudeBinaryPath: String?     // 为空则自动发现
    var model: String?                // nil = CLI 默认；或 sonnet/opus/haiku/fable
    var effort: String?               // nil / low / medium / high / xhigh / max
    var permissionMode: PermissionMode // .ask / .acceptEdits / .bypass
    var remoteToolsRequireApproval: Bool // 默认 false（远程工具自动放行）
    var environment: [String: String] // 传给 claude 的额外环境变量（如网关/API Key）
    var customSystemPrompt: String?    // 追加到系统提示
}

enum PermissionMode: String, Codable { case ask, acceptEdits, bypass }

struct MachineStatus: Sendable, Equatable {
    var name: String
    var state: OnlineState   // online / offline / unknown
    var channels: Int
    var lastChecked: Date
}

enum RelayState: String { case connecting, connected, reconnecting, failed, stopped }

struct MonitorSnapshot { relay: RelayStatus; machines: [MachineStatus]; bytesIn: UInt64; bytesOut: UInt64 }

struct ChatSession: Codable, Identifiable {
    var id: UUID                 // App 侧会话 id
    var claudeSessionID: String? // CLI --session-id / --resume
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var messages: [ChatMessage]
    var usage: UsageSummary?
}

enum ChatMessageKind: Codable {
    case user(text: String)
    case assistant(text: String)          // Markdown
    case thinking(text: String)
    case toolUse(id: String, name: String, inputJSON: String)
    case toolResult(id: String, name: String, output: String, isError: Bool, durationMs: Int?)
    case system(text: String)             // init / 错误 / 提示
    case result(summary: String, costUSD: Double?, durationMs: Int?, isError: Bool)
}

struct PermissionRequest: Codable, Identifiable {
    var id: String
    var toolName: String
    var inputJSON: String
    var suggestions: [String]
    var requestedAt: Date
}
```

### 6.3 RelayMonitorService（监控服务）

- 持有 `RelayConnection`（从 AdaLocal 复制并适配：接 AdaCore `Client`，保留退避、代际守卫、心跳、`waitConnected`）。
- 持有 `MachineRouter`（复制）：每台机器一条懒建立 exec 会话；`refresh` 并发探活（上限 3）；`reapIdle` 回收。
- 每 15 秒发布一次快照：relay 状态、机器状态、`TrafficStats` 字节数、最近错误。
- 支持手动「刷新」与「重连」（重建连接）。
- UI 通过 `AsyncStream<MonitorSnapshot>` 或 @MainActor 回调消费；服务本身不引用 UI。
- 配置变化（relay URL / token / 机器清单）时优雅停止旧连接并重建。

### 6.4 ClaudeBinaryLocator（工具类）

发现顺序（全部失败才报错，并给出可操作提示）：

1. 设置中的显式路径；
2. `PATH` 中 `claude`（GUI 进程 PATH 通常不含用户目录，仍需保留）；
3. 常见路径：`~/.local/bin/claude`、`/opt/homebrew/bin/claude`、`/usr/local/bin/claude`、`~/.claude/local/claude`；
4. `/bin/zsh -lc 'command -v claude'`（经 ProcessRunner，5 秒超时，失败静默）。

找到后执行 `claude --version` 做一次可用性校验（有界超时）。结果缓存；设置变更时失效。

### 6.5 ClaudeProcessService（核心）

- 每个活跃会话一个 `claude` 子进程；同刻最多一个活跃会话。
- 启动参数（由 `ClaudeArgumentsBuilder` 生成，纯函数、可单测；依据 CLI 2.1.296 与 Agent SDK 0.3.x 的宿主协议核实）：

```
claude --print
       --input-format stream-json
       --output-format stream-json
       --verbose
       --include-partial-messages
       --mcp-config <app-support>/mcp/<session>.json
       --strict-mcp-config
       --append-system-prompt <机器清单 + 控制端角色 + 自定义提示>
       --permission-mode <ask→manual | acceptEdits | bypass→bypassPermissions>
       --permission-prompts host
       --permission-prompt-tool stdio          （ask/acceptEdits；bypass 不需要）
       --allowedTools mcp__ada__exec mcp__ada__file_read …（10 个远程工具名；远程需确认时省略）
       --model <model?> --effort <effort?>
       --session-id <uuid>（新会话）| --resume <id>（恢复）
```

  注意：`--bare` 不可用于订阅登录（它不读 OAuth/钥匙串）；`--verbose` 在 `--print` + stream-json 下必填；stream-json 输入必须搭配 stream-json 输出与 `--print`。

- **控制通道（stdio）**：`--permission-prompt-tool stdio` 是标准输入/输出上的哨兵开关（不是 MCP 工具名），开启后 App 在 stdout 上收到 `control_request`、在 stdin 上回 `control_response`。已核实的三类用法：

  - **权限确认**（CLI → App）：

    ```json
    {"type":"control_request","request_id":"req_1","request":{
      "subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},
      "tool_use_id":"toolu_01...","permission_suggestions":[],"blocked_path":null,
      "decision_reason":"...","decision_reason_type":"rule","agent_id":null}}
    ```

    App → CLI（允许 / 拒绝）：

    ```json
    {"type":"control_response","response":{"subtype":"success","request_id":"req_1",
      "response":{"behavior":"allow","updatedInput":{"command":"ls"},"toolUseID":"toolu_01..."}}}
    {"type":"control_response","response":{"subtype":"success","request_id":"req_1",
      "response":{"behavior":"deny","message":"用户拒绝","interrupt":false}}}
    ```

  - **中断当前轮次（Esc / 停止按钮）**：

    ```json
    {"type":"control_request","request_id":"req_2","request":{"subtype":"interrupt"}}
    ```

  - **会话内切换模型 / 权限模式**：

    ```json
    {"type":"control_request","request_id":"req_3","request":{"subtype":"set_model","model":"opus"}}
    {"type":"control_request","request_id":"req_4","request":{"subtype":"set_permission_mode","mode":"acceptEdits"}}
    ```

    CLI 对 App 发起的 control_request 以 `control_response` 回执；App 需处理 `control_cancel_request`（撤回）与超时。发起请求时 request_id 用 UUID；收到不是自己 request_id 的 control_request 一律按 CLI 请求处理并应答。

  - 权限被拒时 CLI 还会发 `system/permission_denied` 事件并在 `result.permission_denials` 汇总，界面需展示。`control_request` 的 fail 行为是拒绝（fail closed），App 崩溃/卡死不会意外放行。

- **能力完整**：不传 `--tools ""`，保留全部本机工具（用户选择）。
- **配置继承（默认）**：默认加载用户级 Claude Code 配置（`~/.claude/settings.json` 的 env/认证、plugins、hooks、permissions.allow 规则、用户 CLAUDE.md），以保证本机认证与既有工作流开箱可用。设置提供「隔离模式」开关：开启后以 `--safe-mode`/`--setting-sources` 限制加载（具体 flag 在实施时按 CLI 能力选定），不再继承用户插件与权限规则；此时认证需在应用内提供（环境变量或 CLI 登录），界面给出明确说明。
- **继承模式的边界（诚实呈现）**：用户已在 settings 中 allow 规则（如 `Bash(workbench *)`）或 hooks 触发的命令会直接生效，不经过应用的权限 sheet；应用只接管「CLI 原本会询问」的工具调用。设置页展示继承状态与一句说明，README 同步。
- **工作目录**：每个会话绑定一个稳定的工作目录（默认 `~/Library/Application Support/ADA-controller/workspace`，可在设置改为任意目录），会话记录保存该路径；同一会话恢复时沿用同一 cwd，保证 `--resume` 与相对路径行为一致。v1 不做每会话目录选择器。
- **用户轮次输入**（stdin，一行 JSON；保持 stdin 打开即可连续多轮，首轮只发一次 `system/init`）：

  ```json
  {"type":"user","message":{"role":"user","content":[{"type":"text","text":"列出 win-pc 的进程"}]},"parent_tool_use_id":null}
  ```

  关闭 stdin 表示输入结束：CLI 会跑完当前轮次后退出。每轮以一条 `result` 事件收尾（`success` 或 `error_*`）；后台任务可能在 `result` 之后另起轮次，App 以事件类型而非进程退出判断轮次结束。
- stdout：逐行解析事件（`system`/`assistant`/`user`/`stream_event`/`result`/`tool_progress`/`tool_use_summary` 等），映射为 `ChatMessage` 并增量发布；`stream_event`（需 `--include-partial-messages`）用于助手文本与工具参数的逐字渲染；保留原始事件供「原始事件」检查器。
- **MCP 工具进度不会进入事件流**：CLI 不把 `notifications/progress` 转成 stream-json 事件。策略：工具卡片显示「运行中 + 已用时」（利用 `tool_progress` 心跳，30 秒一次）与完成后的完整结果；v1 不做远端命令逐行实时输出（列入后续候选）。
- **会话内实时控制**：停止生成 = 发 `interrupt`（不杀进程）；模型切换 = `set_model`；权限模式切换 = `set_permission_mode`；effort 是启动参数，修改后下一会话生效（设置页明示）。若 `interrupt` 不被目标 CLI 版本接受，降级为结束进程并以 `--resume` 恢复（界面提示）。
- stderr：捕获到日志面板（不阻塞 stdout 读取）。
- 生命周期：进程退出→记录退出码→若用户未主动停止则标记会话中断并提供「重新连接/恢复」；崩溃不传播到 App。
- 结束会话：先关闭 stdin，等待当前轮次结束与进程退出（最多约 10 分钟的后台收尾不可接受，实际等待 5 秒），再 SIGTERM，再 SIGKILL；全部经 ProcessRunner 捕获异常。Esc/停止按钮只中断轮次，不结束会话。
- 环境：继承 `ProcessInfo.environment`，剔除嵌套 Claude 会话变量（`CLAUDECODE`、`CLAUDE_CODE_*`），叠加用户配置的 environment。
- 认证错误识别：result 事件 `is_error=true` 且包含 `Not logged in` 时，映射为可操作提示（「请在终端运行 claude 完成登录，或在此填写 API Key/网关」）。
- **风险与降级**：stream-json 与 `--permission-prompt-tool` 属于 CLI 的宿主协议，版本升级可能变化。设计上把所有 flag 集中在 `ClaudeArgumentsBuilder`，解析集中在 `ClaudeStreamDecoder`，并附 CLI 版本探测与「原始事件」面板；若权限回调在目标版本不可用，降级为 `--permission-mode acceptEdits`（并在界面明示），绝不在未告知的情况下 bypass。

### 6.6 MCP 层与 ada-mcp helper

- `ada-mcp` 是随包 CLI 可执行文件（`Contents/Helpers/ada-mcp`），参数 `--config <path>`。
- 启动时读取 helper 配置（App 在启动 claude 前写入，0600）：relayURL、clientToken、machines。
- 提供 10 个远程工具（复用 `ToolCatalog` 与 `LocalMCPServer`，参数含必填 `machine`）。
- stdout 只写 NDJSON；日志写 stderr（App 捕获）与可选文件。
- stdin EOF / SIGTERM 时关闭 relay 连接并退出。
- 安全：MCP 配置用 `--strict-mcp-config`，隔离用户既有 MCP（本机已存在一个用户级 `ada` server，不能污染行为）；helper 不监听任何 TCP 端口，只出站连接 relay。

### 6.7 ControlChannel（权限与生成控制）

- 与 `ClaudeProcessService` 同属一个进程内的组件：负责 stdout 上 `control_request` 的解析、权限 sheet 的呈现编排（通过注入的 `PermissionPrompting` 协议调用 UI）、`control_response` 的写回与超时。
- 处理三类 CLI 请求：`can_use_tool`（权限）、`initialize` 等 SDK 控制请求（若无需要，按协议回成功/空结果）、未知 subtype（回错误但不中断进程）。
- App 主动发起的请求（`interrupt` / `set_model` / `set_permission_mode`）带 UUID `request_id`，等待对应 `control_response`；超时（5 秒）后界面提示失败，不重试风暴。
- 权限决定：允许一次 / 本会话总是允许此工具 / 拒绝；超时（60 秒）或 App 不可用一律拒绝（fail closed）。
- 权限请求入队串行呈现（同一时刻一个 sheet）；会话结束或中断时清空未决请求并回拒绝。
- 可测试：`ControlChannel` 只依赖 `Data` 读写闭包与 `PermissionPrompting`，单测可直接喂 JSON 断言输出。

### 6.8 配置与密钥

- 非敏感配置：`~/Library/Application Support/ADA-controller/config.json`（目录 0700，文件 0600）。
- client token：Keychain（service `com.ada-vinci.ADA-controller`，account `client-token`），经 `SecretStore` 协议抽象；测试用内存实现。
- **额外环境变量**：键名存 config，值整体以 JSON 存入 Keychain（account `claude-environment`），界面掩码显示；避免 `ANTHROPIC_AUTH_TOKEN` 等网关密钥落盘明文。
- **Claude 配置继承**：默认模式下 CLI 自行读取 `~/.claude`；隔离模式下不读取，所需 env/凭据由上述 Keychain 环境变量提供。
- 兼容导入：可选「从 AdaLocal 配置导入」（读取 `~/Library/Application Support/AdaLocal/config.json` 的 relayURL/machines；token 一并导入需用户确认）与「从 ada-vinci 凭据文件导入」（`~/.config/ada-vinci/relay-credentials.txt`，格式为 `client_token: …` 等键值行；界面只回显掩码后的 token）。
- 永不把 token 写入日志、界面回显或 mcp 配置文件（helper 配置含 token，但为 0600 且位于用户目录；UI 与日志全局掩码任何疑似密钥长串）。

### 6.9 会话与转录存储

- `~/Library/Application Support/ADA-controller/sessions/<uuid>.json`，0600；保存消息、Claude session id、用量。
- 标题：首条用户消息截断（40 字符），可重命名。
- 侧栏列出历史会话（最近更新排序），点击打开；打开历史会以 `--resume` 启动新进程（若 CLI 支持），失败则作为只读转录展示并提示。
- v1 不做多会话并行运行。

### 6.10 日志

- `LogStore`：有界环形缓冲（2000 条），结构化（时间/级别/来源/文本），内存 + 可选文件 `~/Library/Application Support/ADA-controller/logs/ada-controller.log`（滚动上限 5 MB）。
- 来源：relay、helper stderr、claude stderr、控制通道、应用生命周期。
- UI：设置「高级」页与状态弹窗中可查看/导出；错误日志全局掩码密钥。

## 7. 界面设计（HIG）

### 7.1 主窗口

`NavigationSplitView`：

- **侧栏**（约 260pt，`.regularMaterial` 背景）：
  - 顶部 relay 状态卡：彩色状态点 + 「已连接 / 重连中 / 未连接」+ 地址小字；点击弹 popover（错误、流量、重连按钮）。
  - 「被控机器」分区：每行 状态点 + 机器名 + 通道数；hover 显示「探活」按钮；空态引导去设置添加。
  - 「会话」分区：+ 新对话按钮；历史列表（标题 + 相对时间）。
  - 底部：日志入口（齿轮/列表图标）。
- **详情**：聊天视图。

### 7.2 聊天视图

- 消息列表：`ScrollView` + `LazyVStack`，自动滚到底部（用户上滚时暂停跟随，显示「回到最新」胶囊）。
- 用户消息：右对齐、`.regularMaterial` 气泡、可选择文本。
- 助手消息：左对齐无气泡、Markdown 渲染（`AttributedString(markdown:options:)`，支持代码块等宽 + 横向滚动），流式文本带光标。
- 思考块：默认折叠，`DisclosureGroup`，「思考过程」小字。
- 工具卡片：图标 + 工具名 + 目标机器（从参数解析 machine）+ 一行参数摘要；展开后：参数 JSON（等宽、可复制）、运行中状态与已用时（`tool_progress` 心跳）、完成后的完整结果/错误、耗时。远程 exec 卡片提供「复制命令」。v1 不展示远端命令的逐行实时输出（CLI 不转发 MCP progress）。
- 结果摘要：每个助手回合结束显示 model、耗时、cost（若 CLI 提供）、tokens。
- 空态：欢迎卡片 + 三条例子（「列出 win-pc 的进程」「读取远端日志」「检查磁盘占用」）+ 机器在线状态。
- 输入区：多行 `TextEditor`（1–8 行自适应），占位提示；发送 ⌘↩；运行中显示停止按钮（发 `interrupt`，不杀进程）；下方小工具栏：机器选择（写入系统提示的当前关注机器）、模型（会话内即时切换）、effort（下一会话生效，标注）、新建对话。
- 错误：内联错误条（可展开详情 + 修复建议），不弹阻塞式 alert（除非进程无法启动）。

### 7.3 设置（标准 Settings scene）

- 一般：relay URL、client token（SecureField + 「测试连接」）、Claude CLI 路径（「自动检测」按钮 + 版本显示 + 登录状态）、模型、effort、权限模式（询问 / 自动接受编辑 / 完全放开，附说明）、「继承用户 Claude 配置」开关（默认开；关闭后为隔离模式并解释影响）、本机会话工作目录（默认应用 workspace）。
- 机器：机器名增删改、状态点、刷新、从 AdaLocal/凭据文件导入。
- 高级：额外环境变量（键值表格）、远程工具是否需确认、自定义系统提示、登录检测、日志查看/导出、打开数据目录。

### 7.4 视觉与材质

- 标准 macOS 控件、系统字体（.body/.title3/.caption 语义字体）、系统强调色（可改为品牌色 AccentColor）。
- 毛玻璃：侧栏/弹窗/卡片使用 `.regularMaterial`、`.thinMaterial`；状态 popover 与权限 sheet 使用材质背景。
- 深色模式自动适配；窗口标题栏统一、无自定义红绿灯。
- 键盘：⌘N 新对话、⌘, 设置、⌘↩ 发送、Esc 中断当前轮次（不结束会话）、⌘F 侧栏/消息内查找（v1 可选）。
- 可访问性：所有状态点带文本标签与 VoiceOver 描述；对比度满足系统要求。

## 8. 安全设计

- 凭据：Keychain；配置文件与 socket 权限收紧；日志与 UI 全局掩码。
- MCP 隔离：`--strict-mcp-config` 仅加载我们生成的 `ada` server。
- 权限：默认「询问」；CLI 原本会询问的本机工具经 stdio 控制通道弹原生 sheet；用户 settings 中已显式 allow 的规则与 hooks 在继承模式下直接生效（设置页与 README 明示，可切隔离模式规避）。远程工具默认放行（用户选择的完整能力定位），可在设置改为需确认；「完全放开」需显式选择并在界面常驻警示条。
- 入侵面：应用与 helper 不监听任何 TCP 端口（仅 stdio、Unix 域内的系统调用与出站 relay 连接）；helper 配置 0600；权限控制通道是 claude 子进程的私有管道，其他本地进程无法注入——控制请求的伪造面仅限子进程自身。
- 进程：所有 spawn 走 `ProcessRunner`（超时、退出回调、异常捕获、强制终止兜底）；不拼接 shell 字符串（exec 工具本身是远端语义；本机仅启动已知二进制与参数数组）。
- 供应链：零第三方运行时依赖；构建期仅使用 XcodeGen（仓库既有实践）与 Xcode 工具链。

## 9. 构建、签名、公证

- `project.yml`（XcodeGen 2.45.x）：targets = `AdaControllerApp`（app）、`AdaControllerUI`（static lib）、`AdaControllerCore`（static lib）、`ada-mcp`（command line tool，嵌入 app 的 Helpers 目录）、`AdaControllerCoreTests`（unit test）。
- 依赖：`../AdaCore` Swift Package（AdaProtocol/AdaTransport/AdaClient）。
- 本地开发：`scripts/build.sh` → xcodegen + xcodebuild Debug + ad-hoc 签名 + 启动验证。
- 发布：`scripts/release.sh` → universal Release archive → Developer ID Application 签名（由环境变量 `DEVELOPER_ID` 指定）→ 导出 .app。
- 公证：`scripts/notarize.sh` → `xcrun notarytool submit --wait`（keychain profile 或 App Store Connect API Key）→ `xcrun stapler staple` → `spctl --assess` 验证。
- 无开发者账号时：ad-hoc 签名 + 说明文档（首次打开右键 → 打开，或 `xattr -dr com.apple.quarantine`；仅限自用构建）。
- 公证需要用户自己的 Apple Developer 凭据；脚本参数化并在 README 中给出创建 app-specific password/profile 的步骤。

## 10. 测试策略

自动化（XCTest，`AdaControllerCoreTests`）：

- 配置校验与往返（relayURL、machines 去重、权限模式）。
- 密钥：Keychain 接口的内存替身与存取一致性。
- 参数构造：权限模式/模型/effort/远程工具白名单/会话恢复的完整参数快照测试。
- stream-json 解码：用录制的 CLI 事件样本（init、assistant 文本、tool_use、tool_result、stream_event、tool_progress、result、错误）驱动，断言模型输出。
- ProcessRunner：启动 `/bin/sh -c 'exit 3'`、超时终止、stdout/stderr 捕获、异常不崩溃。
- ControlChannel：`can_use_tool` 允许/拒绝/超时 fail-closed、`interrupt`/`set_model`/`set_permission_mode` 的请求与回执关联、未知 subtype 容错、`control_cancel_request`。
- 转录存储：保存/加载/损坏文件容错。
- 现有协议层（AdaCore）测试作为回归门槛。

手工验收（README 清单）：

1. 本地 relay（仓库 Go 服务或生产 relay）+ 探针 agent；
2. App 连接、机器在线；
3. 新建对话，问「列出 win-pc 的进程」，工具卡片展示并返回；
4. 本机 Bash 触发权限 sheet，拒绝/允许各一次；
5. 断网 → 重连状态正确；
6. 杀 claude 进程 → 界面提示、恢复可用；
7. 深色模式、VoiceOver、窗口缩放目视。

## 11. 交付物与目录结构

代码注释采用中文、按用户要求「详细」：每个文件的模块职责、公开类型的用途、非显然的并发/安全/协议处理写清楚；不复述显而易见的语句。`README.md` 包含架构图、目录说明、Assets 资源说明（AppIcon 生成方式、AccentColor）、构建/测试/发布/公证/排障分步指南。

```
ADA-controller/
├── project.yml
├── README.md                        # 架构、构建、测试、发布、公证、排障
├── .gitignore
├── Sources/
│   ├── AdaControllerApp/
│   │   ├── AdaControllerApp.swift
│   │   ├── AppCommands.swift
│   │   ├── Info.plist
│   │   └── Assets.xcassets/ (AppIcon.appiconset, AccentColor.colorset)
│   ├── AdaControllerUI/
│   │   ├── AppState.swift
│   │   ├── Views/ (MainWindowView, SidebarView, ChatView, MessageRowView,
│   │   │          ToolCallCardView, ComposerView, RelayStatusView,
│   │   │          PermissionSheet, EmptyStateView, RawEventsView)
│   │   ├── Settings/ (SettingsView, GeneralSettingsTab, MachinesSettingsTab,
│   │   │              AdvancedSettingsTab)
│   │   └── Theme/ViewModifiers.swift
│   ├── AdaControllerCore/
│   │   ├── Models/ (AppConfig, MachineStatus, ChatSession, ClaudeEvent,
│   │   │            MonitorSnapshot, PermissionRequest)
│   │   ├── Services/ (ConfigStore, SecretStore, RelayMonitorService,
│   │   │             RelayConnection, MachineRouter, MachineSession,
│   │   │             ClaudeBinaryLocator, ClaudeProcessService,
│   │   │             ClaudeArgumentsBuilder, ClaudeStreamDecoder,
│   │   │             MCPConfigBuilder, ControlChannel,
│   │   │             TranscriptStore, LogStore)
│   │   ├── MCP/ (MCPServer, ToolCatalog)
│   │   └── Utilities/ (ProcessRunner, LocalNetwork, JSONLineCodec, Formatters)
│   └── ada-mcp/main.swift
├── Tests/AdaControllerCoreTests/ (8–10 个测试文件)
├── Resources/ (生成的 .icns / 图标源)
└── scripts/ (generate-project.sh, build.sh, release.sh, notarize.sh,
             verify-app.sh, make-icon.swift)
```

## 12. 实施顺序（供计划阶段展开）

1. 工程骨架 + XcodeGen + 空窗口 + 图标生成脚本 + 构建脚本。
2. Core 模型/配置/密钥 + 测试。
3. RelayConnection / MachineRouter / MachineSession 复制适配 + 监控服务。
4. MCP server + ToolCatalog + ada-mcp helper。
5. ControlChannel（`can_use_tool` 权限 sheet、`interrupt`/`set_model`/`set_permission_mode`）。
6. Claude 进程服务 + 参数构造 + stream-json 解码 + 测试。
7. UI：主窗口/侧栏/聊天/工具卡片/设置。
8. 会话存储与恢复。
9. 打包、签名、公证脚本 + README 指南。
10. 全量验证：构建、测试、真实 relay 手工验收。

## 13. 已由我做出的实现层决定（可复核）

- 复制 AdaLocal 客户端核心而不是重构共享包：不触碰用户正在使用的 AdaLocal，降低回归风险；未来可再抽取共享模块。
- Keychain 存 token，其余配置用 0600 JSON：符合「原生 API」并兼顾可调试性。
- helper 独立进程而非 App 内 socket MCP：崩溃隔离、生命周期跟随 claude、无需常驻 socket 服务。
- 权限确认与生成控制走 CLI 的 stdio 控制协议（`--permission-prompt-tool stdio`），不做 helper↔App 的权限 socket：少一个 IPC 面、fail-closed 由 CLI 保证，并顺带获得 `interrupt`/`set_model`/`set_permission_mode`。
- 远程工具默认放行、本机工具默认询问：贴合「控制端」定位，同时满足用户选择的「完整能力」。
- 默认继承用户 Claude 配置（认证/插件/hooks/allow 规则），提供隔离模式开关：优先保证开箱可用；继承带来的「既有 allow 规则不弹窗」在 UI 与文档中明示。
- 每个会话固定工作目录（默认应用 workspace，可在设置修改并随会话保存）：保证 `--resume` 与相对路径稳定，避免引入额外的目录选择器。
- 额外环境变量的值存 Keychain、界面掩码：避免网关密钥明文落盘。
- 中文 UI 文案、英文标识符：与项目文档和用户语言一致。
- 不做端口转发与机器自动发现：明确列入非目标，避免 v1 失焦。

## 14. 风险与缓解

| 风险 | 缓解 |
|---|---|
| stream-json 与 `--permission-prompt-tool stdio` 属于 CLI 宿主协议（哨兵未公开文档化），升级可能变化 | 集中 flag 构造与事件解码；启动时探测 CLI 版本并要求 ≥2.1；原始事件面板；控制请求未知 subtype 容错；降级路径与 UI 明示 |
| GUI 进程无法使用 CLI 的登录态（沙箱/钥匙串差异） | 启动前检测；错误可操作提示；支持 API Key/网关环境变量；README 排障 |
| 生产 relay 的 client token 未在仓库 | 设置中手动填写 + 从凭据文件导入；永不回显明文 |
| 公证依赖用户 Apple Developer 账号 | 脚本参数化；ad-hoc 路径完整可用并文档化 |
| 远程探活造成 agent attach/detach 抖动 | 降低探活频率、复用已建会话 ping、空闲会话回收策略同 AdaLocal |
| 权限确认拖慢远程操作 | 远程工具默认放行；本会话「总是允许」；设置可关闭本机提示（显式） |
| 继承用户 Claude 配置导致既有 allow 规则/hooks 绕过权限 sheet | 设置页与 README 明示；提供隔离模式；权限模式可强制 manual |
| 额外环境变量含网关密钥 | 值存 Keychain，界面掩码，日志全局掩码 |
