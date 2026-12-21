# 控制端多智能体选择（Claude / Hermes）设计

## 目标

在 ADA-controller（不改 relay / agent / 线上协议）中支持按会话选择后台智能体：

- 新建会话时在 **Claude** 与 **Hermes** 中二选一；选择在会话创建后固定，写入会话转录，旧转录缺省视为 Claude。
- Hermes 会话与 Claude 会话对等：支持单选/多选绑定被控机器（relay 与直连），加载随包 `ada-mcp` helper，
  远程工具只接受绑定列表内的 `machine`，直连操作逐次经 App 审批，开启「远程工具调用需逐次确认」时
  ada 远程工具同样逐次弹窗确认；会话日志、转录持久化与恢复、消息/思考/工具卡片渲染、权限 sheet
  全部复用现有管线。
- 设置页可配置**默认智能体**（新建会话 sheet 的初始选择）与 **hermes-acp 可执行文件路径**（可自动检测）。
- 界面标识当前会话使用的智能体（侧栏标签、输入区提示文案、状态/日志来源）。

## 非目标

- 不修改 relay、agent 与线上协议。
- 不做会话内切换智能体；不迁移既有会话的智能体。
- 不驱动 Hermes Agent 桌面 App 的窗口；只通过本机 `hermes-acp`（ACP stdio JSON-RPC 服务）接入。
- 不改变 Claude 现有 stream-json 协议与行为，不回归现有测试。
- 不做 Hermes 模型选择器 UI（设置里的 `model` 字段只对 Claude 生效；Hermes 使用其自身配置的默认模型，
  界面只展示 ACP 上报的当前模型名）。
- 不控制 Hermes 自身工具的启用范围（Hermes 的本地工具与用户在其 `~/.hermes/config.yaml` 配置的
  MCP server 仍属于 Hermes 的工具面，见 §8 边界说明）。

## 方案选择

采用 **A. Hermes ACP 适配层，复用现有事件管线**：

- 新增 `HermesBinaryLocator`、`HermesACPClient`、`HermesProcessService`，把 ACP 通知/响应翻译成现有
  `ClaudeProcessEvent` / `ClaudeEvent`，`ChatController` 按会话的 `agentKind` 路由到对应进程服务；
  归约器、消息模型、转录、日志、权限 sheet 与既有测试基本不动。
- 绑定会话仍由 `MCPConfigBuilder` 生成同一份 helper 配置，作为 `mcpServers` 传给
  `session/new` / `session/resume`。
- 目标实现：本机安装的 `hermes-acp`（当前为 Hermes Agent.app 内置 payload v1.0.8，ACP 服务后端接
  Hermes gateway）。设计只依赖 ACP 协议面，不依赖 gateway 内部 RPC；握手超时覆盖 gateway 首次自动拉起耗时。
- 权衡：`ClaudeEvent` 被复用为内部协议，Hermes 的 result 是合成事件、成本字段为空；以后接入第三种
  智能体时可能需要抽象中立事件模型，本次不做。

放弃的方案：

- **B. 抽出全新的中立 `AgentSession` / `AgentEvent` 协议并重写归约器、`ChatController` 与持久化**：
  长期更干净，但改动面与回归风险显著更大，对本次需求没有额外功能收益。
- **C. 只做「打开 Hermes」的桥接**：不在内嵌聊天中集成，无法统一远端绑定与审批，不满足需求。

## 关键设计

### 1. 会话模型与持久化

`ChatMessage` 等消息模型不变。新增：

```swift
/// 会话使用的后台智能体。
public enum AgentKind: String, Codable, Sendable, CaseIterable {
    case claude
    case hermes
    public var displayName: String   // "Claude" / "Hermes"
    public var logSource: String     // "claude" / "hermes"
}
```

`ChatSession` 新增字段（`Codable` 显式实现同步更新）：

- `agentKind: AgentKind`：`decodeIfPresent`，旧转录缺失时取 `.claude`（保持兼容）；`encode` 始终写出。
- `hermesSessionID: String?`：Hermes ACP `sessionId`（`session/new` 返回值），用于重开会话时
  `session/resume`；`decodeIfPresent`，旧转录缺失为 nil。
- `claudeSessionID` 语义不变，只供 Claude `--resume` 使用。两者互不串用。

### 2. 配置与设置

`AppConfig` 新增（`init(from:)` 全部 `decodeIfPresent`，`encode` 写出）：

- `defaultAgent: AgentKind = .claude`。
- `hermesBinaryPath: String? = nil`：nil 表示按定位器顺序自动发现。

`SettingsDraft` / `SettingsView` 同步加入这两个字段（载入、基线比较、保存合并、保存后回填）。
`AgentSettingsTab`：

- 新增「默认智能体」组：Picker（Claude / Hermes），说明“只影响新建会话的初始选择”。
- 新增「Hermes CLI」组：路径输入框 + 「自动检测」按钮（调用 `HermesBinaryLocator().locate(explicitPath:)`
  把找到的路径写回草稿并探测版本）+ 版本/未找到提示。
- 既有「后台智能体」组标题改为「Claude 自定义 agent」，内容不变。

### 3. 新建会话选择与界面标识

- `AppState.requestNewChat` 改为**总是**弹出 `NewChatSheet`（即使未配置机器），以便选择智能体；
  未配置机器时 sheet 内主机区域显示“尚未配置被控机器，将创建本机会话”。
- `NewChatSheet` 新增「智能体」单选（分段按钮或 Picker：Claude / Hermes），每次呈现时重置为
  `config.defaultAgent`；底部摘要包含所选智能体；确认时调用
  `appState.createNewChat(boundMachines:directBindings:agent:)`，把 `agentKind` 写入 `ChatSession`。
- `ChatController` 暴露只读 `agentKind: AgentKind` 与 `agentDisplayName`（取自 `activeSession`，
  无会话时 `.claude`）。`agentKind` 还用于日志来源（`agent.logSource`）与错误文案。
- 替换界面上硬编码的 “Claude” 运行提示：`ComposerView` 的“Claude 正在执行任务…”“正在启动 Claude…”
  “Claude 尚未启动。”与 `ChatView` 的“正在启动 Claude…”，以及 `ChatController` 中面向用户的
  “未找到 claude CLI”之外的通用提示，均使用 `agentDisplayName`（Claude 会话文案保持与原来一致）。
- `SidebarView` 会话行在标题旁加一个小标签显示 `Claude` / `Hermes`（沿用现有 `Capsule` 徽章样式）。
- `MessageRowView` 的模型标签仍取 `chat.model`：Claude 会话为 `config.model`；Hermes 会话为 ACP
  `models.currentModelId`（未上报时 nil）。

### 4. Hermes 可执行文件定位

新增 `HermesBinaryLocator`（对齐 `ClaudeBinaryLocator` 的结构与约定）：

- `locate(explicitPath:)` 顺序：显式路径（存在且可执行）→ 注入候选链（测试）→ PATH 各目录下的
  `hermes-acp` → `~/.local/bin/hermes-acp` →
  `/Applications/Hermes Agent.app/Contents/Resources/agent-payload/bin/hermes-acp` →
  `/opt/homebrew/bin/hermes-acp`、`/usr/local/bin/hermes-acp` →
  `/bin/zsh -lc 'command -v hermes-acp'`（5 秒超时，静默失败）。
- `version(at:)` 运行 `hermes-acp --version`（`ProcessRunner`，5 秒超时），取 trim 后第一个空白 token
  （例如 `1.0.8`）；失败返回 nil。
- 找不到时 `ChatController.fail`：
  “未找到 hermes-acp CLI：请在设置中指定可执行文件路径，或先安装 Hermes Agent
  （终端运行 hermes-acp --version 验证可用）。”

### 5. Hermes ACP 客户端与进程服务

新增 `HermesACPClient`（NDJSON JSON-RPC 2.0 编解码与请求关联）与 `HermesProcessService`
（actor，生命周期接口与 `ClaudeProcessService` 同形：`start / send / interrupt / setModel /
setPermissionMode / stop`，事件类型仍为 `ClaudeProcessEvent`）。

对接的 ACP 实现为 ACP 协议标准方法：`initialize`、`session/new`、`session/resume`、`session/prompt`、
`session/cancel`、`session/set_model`、`session/set_mode`、客户端请求 `session/request_permission`、
通知 `session/update`。当前安装版本（Hermes Agent.app 内置 v1.0.8）的 ACP 服务会把会话托管给本机
Hermes gateway（首次使用可能自动拉起守护进程，耗时数秒到数十秒）；客户端不感知其内部，只保证握手有
足够的超时与清晰的失败文案。

#### 启动与握手

- 进程：`Process` + 三条 `Pipe`，`executableURL = hermes-acp`，`arguments = []`，
  `currentDirectoryURL = workspace`，`environment` = `ClaudeEnvironment.sanitized(ProcessInfo.env)`
  合并钥匙串/配置注入的额外环境变量（不剔除 `HERMES_*`，不做额外的 Hermes 配置隔离，见 §8）。
- stdout/stderr 用与 `ClaudeProcessService` 相同的 `readabilityHandler` + `LineSplitter`
  （`NDJSONLimits.maxLineBytes` 上限；stdout 超限按相同方式以 `.failed` 收尾；stderr 逐行发
  `.stderrLine`）。
- 协议：每行一个 JSON 对象；客户端请求 id 为递增整数；按 id 关联响应；无 id 为通知；带 id 且有
  `method` 为 agent→client 请求（仅预期 `session/request_permission`，未知方法回 JSON-RPC 错误
  `-32601`）。响应错误对象转为请求失败并保留 `message`。
- 握手（`start` 在握手完成或失败后才返回令牌；超时上限 60 秒，可注入用于测试）：
  1. `initialize`：
     `{"protocolVersion":1,"clientCapabilities":{},"clientInfo":{"name":"ADA-controller","version":"<Version>"}}`。
  2. 会话建立：
     - `session.hermesSessionID` 非空 → `session/resume`
       `{"cwd": <path>, "sessionId": <id>, "mcpServers": [...]}`；
     - 否则 → `session/new` `{"cwd": <path>, "mcpServers": [...]}`，采用响应里的 `sessionId`
       （发 `.sessionID` 事件）。
     - `ResumeSessionResponse` 按 ACP 规范**不含** `sessionId`；恢复成功时沿用已存的
       `hermesSessionID`（当前实现的 gateway 以逻辑会话 id 为别名，后续 prompt 使用该 id 有效）。
     - **恢复失败回退**：`session/resume` 返回 JSON-RPC 错误，或恢复后第一条 `session/prompt`
       返回错误 / 无任何通知且 `stopReason == "refusal"`，则视为会话已不存在：改发 `session/new`
       （相同 `cwd` 与 `mcpServers`），发 `.sessionID(新 id)` 更新转录，并重发该条 prompt 一次
       （新会话附上下文块）。重试仍失败则按普通错误结束轮次。
  3. **恢复历史回放去重**：当前实现的 `session/resume` 会在响应之前用 `session/update` 回放全部历史
     （`user_message_chunk` / `agent_message_chunk` / `agent_thought_chunk` / 重构的 `tool_call` 与
     `tool_call_update`）。App 的转录已是消息权威来源，因此从发出 `session/resume` 到其响应返回期间，
     丢弃该会话的所有 `session/update`（不映射、不提交、不追加消息），避免重复工具卡片与重复助手
     文本。回放条数计入原始事件日志即可。
  4. 握手成功后发 `.stateChanged(.running)`、`.sessionID(sessionId)`（新建分支）；若响应含
     `models.currentModelId`，发 `.modelChanged(modelId)`。
  5. 任何请求失败 / 超时 / 进程提前退出 → 终止进程并发
     `.stateChanged(.failed(中文可操作文案))`（超时文案提示检查 Hermes gateway 是否可用）。
- `mcpServers` 取值：
  - 绑定会话（`boundMachines` 非空）：
    `[{"name":"ada","command":"<helperPath>","args":["--config","<helperConfigPath>"],"env":[]}]`
    （与 Claude `mcp-config.json` 中的 `ada` 条目等价）；
  - 本机会话：`[]`（不启动 helper）。
- `ClaudeProcessEvent` 新增分支 `.modelChanged(String?)`；Claude 服务从不发送，Hermes 服务在
  握手/切换模型后发送；`ChatController` 收到后更新 `model`。

#### 发送与轮次

- `send(text:focusMachine:)`：写 `session/prompt`

  ```json
  {"sessionId":"...","prompt":[{"type":"text","text":"<首轮上下文块>"},{"type":"text","text":"<用户文本>"}]}
  ```

  - 上下文块只在本进程会话**首轮**附带（进程重启/恢复后首轮再带一次）；内容由新增的
    `AgentPromptBuilder.systemPrompt(agent:boundMachines:hasDirectMachines:customSystemPrompt:)`
    生成。Claude 分支与现有 `ClaudeArgumentsBuilder.systemPrompt` 逐字节一致（后者改为委托，既有测试
    输入输出不变）；Hermes 分支语义相同（中文回复要求、本机/绑定说明、机器清单、直连提示、
    `customSystemPrompt`），但远程工具描述不写死工具前缀：当前 gateway 会把编辑器 MCP server 重命名为
    `editor_ada_<hash8>`，工具名形如 `mcp__editor_ada_<hash8>__exec`；其它实现可能是
    `mcp__ada__exec`。文案改为“ada 的远程 MCP 工具（工具名以 `mcp__` 开头且包含 `ada`，例如
    exec/file_read/file_stat 等），并在参数中显式提供 machine”。
  - 用户文本以 `/` 开头时（可能是 Hermes 斜杠命令如 `/model`、`/reset`），本次不附上下文块且不消耗
    首轮标记，等第一条非 `/` 开头的普通文本再附带，保证斜杠命令原样生效。
  - 用户文本块沿用现有焦点前缀规则：`focusMachine` 非空时为
    `"[控制端上下文] 当前关注机器：<machine>\n\n" + text`（与 `UserTurnEncoder` 相同）。
  - 首轮请求失败时 `contextSent` 保持 false，下一条消息重试。
- `interrupt()`：写通知 `session/cancel` `{"sessionId":"..."}`（ACP 无回执；运行中且已写成功即返回
  true，界面立即允许发送下一条，后续 `session/prompt` 以 `stopReason: cancelled` 收尾）。
- `setModel(_:)`：`session/set_model` `{"sessionId":"...","modelId":"..."}`，响应成功返回 true。
- `setPermissionMode(_:)`：映射到 Hermes ACP 模式并发 `session/set_mode`
  `{"sessionId":"...","modeId":"..."}`：`ask → default`、`acceptEdits → accept_edits`、
  `bypass / auto → dont_ask`；响应成功返回 true，否则 false。

#### 流式文本与工具事件的映射（ACP → 现有内部事件）

所有通知 `method = "session/update"`，`params = {sessionId, update}`。仅处理当前 `sessionId`
（恢复回放窗口除外，见上）。

Hermes 只发增量 chunk（`agent_message_chunk` / `agent_thought_chunk`，当前 gateway 每条带
`messageId`，切换消息或工具调用时变化），没有 Claude 的“完整 assistant 块”事件；现有
`ChatEventReducer` 只在 `.assistantText` / `.assistantThinking` 时才追加消息并清空流式缓冲。
因此 `HermesProcessService` 维护每轮的累积器：

- 收到 `agent_message_chunk`（`content.type == "text"`）：发 `.textDelta(text)` 供界面实时流式显示，
  同时累加到当前文本段。
- 收到 `agent_thought_chunk`（`content.type == "text"`）：发 `.thinkingDelta(text)`，累加到当前思考段；
  若已有未提交的文本段则先提交（见下）。
- **提交时机**（发 `.assistantText(已累积全文)` / `.assistantThinking(已累积全文)` 并清空对应累积器，
  与 Claude 先 delta 后完整块的行为一致，归约器据此生成消息并替换流式气泡）：
  1. `messageId` 变化时（新消息）；
  2. 收到 `tool_call` 之前（工具前的旁白单独成条，与工具卡片顺序一致）；
  3. 文本开始而思考段非空时提交思考段；
  4. `session/prompt` 响应到达（轮次结束）时；
  5. 进程退出/失败收尾时（有内容就提交）。
  空段或纯空白段不提交。
- 其余映射表：

| ACP `update.sessionUpdate` | 发出的 `ClaudeEvent` | 说明 |
|---|---|---|
| `tool_call` | `.toolUse(id: toolCallId, name: title 非空 ? title : (kind 非空 ? kind : "tool"), inputJSON: compactSortedJSON(rawInput) 或 "{}")` | 先提交未提交的文本/思考段；记录 `toolCallId → name` 与开始时间 |
| `tool_call_update`（`status` 为 `pending` / `in_progress`） | `.toolProgress(id: toolCallId, name: 已记录名, elapsedSeconds: now - 开始时间)` | 仅心跳，不进消息 |
| `tool_call_update`（`status` 为 `completed` / `failed`） | `.toolResult(id: toolCallId, output: 输出文本, isError: status == "failed")` | 每个 id 只发一次；输出优先 `rawOutput`（字符串原样、否则紧凑排序 JSON），否则拼接 `content` 中的 text 块 |
| `plan`、`usage_update`、`session_info_update`、`available_commands_update`、`current_mode_update`、`config_option_update`、`user_message_chunk` 及其它未知类型 | `.system(subtype: "acp_<sessionUpdate>", sessionID: nil)` | 只进「原始事件」面板排查，归约器不呈现 |
| `session/prompt` 响应 `stopReason` | 先提交未提交段，再 `.result(isError: false, summary: "完成"（end_turn）/ "已中断"（cancelled）/ "拒绝回答"（refusal）/ 其它原样, costUSD: nil, durationMs: 本轮耗时, sessionID: hermesSessionId)` | 结束轮次 |
| `session/prompt` JSON-RPC 错误 | 先提交未提交段，再 `.result(isError: true, summary: "Hermes 错误：<message>", costUSD: nil, durationMs: 本轮耗时, sessionID: hermesSessionId)` | 同样结束轮次；恢复回退规则见握手 |
| 进程意外退出 / stdout EOF（仍有进行中的轮次） | 先提交未提交段并补 `.result(isError: true, summary: "Hermes 进程已退出（退出码 x）", ...)`，再 `.stateChanged(.stopped(exitCode:))` | `.stopped` 恰好一次（EOF 先到时等 200ms 终态回调，与 Claude 相同） |

工具调用名用 ACP 的 `title`（Hermes 已将其格式化为人类可读标题）；`tool_result` 关联与卡片渲染完全
复用现有 `ChatEventReducer`。

#### 权限询问（`session/request_permission`）

agent→client 请求，参数 `{sessionId, toolCall: {toolCallId, title, kind, content, rawInput},
options: [{optionId, kind, name}]}`。当前实现有三类卡片：

- **澄清问题**（clarify）：选项 `optionId` 形如 `choice-N`（kind `allow_once`）与 `skip`（kind
  `reject_once`）。这类选项是候选答案而非允许/拒绝，不能套用允许规则。
- **危险命令 / 编辑确认**：选项 `allow_once`、`allow_session`（kind `allow_always`）、可能的
  `allow_always`、`deny`（kind `reject_once`）、可能的 `deny_always`。

处理规则：

- 任何带 `optionId == "skip"` 的请求（澄清问题）：无论审批模式，直接回
  `{"outcome":{"outcome":"selected","optionId":"skip"}}`（等价于跳过/不回答），不打扰用户。
- 其余请求：
  - `remoteToolsRequireApproval == false`（对齐 Claude bypass 语义）：自动选允许项，`optionId` 优先
    级 `allow_session` → kind `allow_once` → 任一 kind 以 `allow` 开头；都没有则回
    `{"outcome":{"outcome":"cancelled"}}`。
  - `remoteToolsRequireApproval == true`：转换为 `PermissionRequest(id: "acp-<JSON-RPC id>",
    toolName: title 非空否则 kind 否则 "Hermes 工具", inputJSON: compactSortedJSON(rawInput) 或
    "{}", toolUseID: toolCallId, requestedAt: now)`，经 `PermissionPrompting.ask` 呈现现有权限 sheet：
    - `allowOnce` → 选 kind `allow_once` 的选项（回退任一 allow）；
    - `allowSession` → 优先 `optionId == "allow_session"`（回退任一 allow）；
    - `deny` / 超时 → 优先 `optionId == "deny"` 或 kind 以 `reject` 开头的选项，没有则
      `outcome: cancelled`。
- 回应格式：`{"outcome":{"outcome":"selected","optionId":"<id>"}}` 或
  `{"outcome":{"outcome":"cancelled"}}`（fail closed）。
- 进程终止 / `stop` / 会话切换时：所有未决权限请求回 `cancelled` 并 `prompting.cancel(id)`。

#### 停止

与 `ClaudeProcessService.stop` 相同的有界流程：回未决权限 → 关闭 stdin → 最多等 5 秒 →
`SIGTERM` → 等 1 秒 → `SIGKILL`；会话代际校验与 `.stopped` 恰好一次语义一致。

### 6. 远程工具逐次确认（Hermes 对等）

Claude 会话在 `remoteToolsRequireApproval == true` 时通过 CLI 的 `can_use_tool`（manual 模式）
让每个 `mcp__ada__*` 调用都经权限 sheet。Hermes 的 ACP 权限询问不覆盖 MCP 工具，因此为 Hermes 会话
在 **helper 侧**补齐等价确认：

- `MCPHelperConfig` 新增可选字段 `requireRelayApproval: Bool`（`decodeIfPresent` 缺省 false；仅 true
  时 encode，旧配置文件保持兼容）；为 true 时必须提供 `approvalSocket`（校验规则同直连）。
- 仅 **Hermes 会话** 且 `config.remoteToolsRequireApproval == true` 时，`ChatController` 写入
  `requireRelayApproval: true`，并确保该会话启动 `DirectActionServer`（审批 Unix socket）；Claude 会话
  保持现有行为（`can_use_tool` 已覆盖，不设此字段，避免双重弹窗）。
- App 侧 `DirectActionServer` 扩展：新增 `allowedRelayMachines: Set<String>`（默认空集，兼容直连用法）；
  收到审批通道上 `"kind": "relayTool"` 的申请（机器名为 binding 内的 relay 机器名、工具名、冻结的
  参数 JSON）时：
  - 校验机器在 `allowedRelayMachines` 内，否则回 `{"id", "ok": false, "message": "机器不在本会话绑定内"}`；
  - 通过 `DirectActionApproval` 生成待审批项（`DirectActionRequest` 增加可选标记/机器标识以区分直连与
    中继，界面沿用现有审批 sheet，展示机器名、工具名与参数；对中继请求不区分只读/非只读，**全部 11 个
    工具都需确认**，与 Claude manual 模式一致）；
  - 用户批准 → 回 `{"id", "ok": true, "approved": true}`，由 helper 自己经 relay 执行；拒绝/超时/撤回
    → `{"id", "ok": false, "message": <原因>}`，helper 把拒绝原因作为工具错误返回给模型；
  - App 不代执行中继工具，不持有新凭据；签名对端校验、socket 0600、请求参数冻结、60 秒超时、会话结束
    拒绝未决请求等安全性质全部沿用。
- helper 侧（`ada-mcp`）：`requireRelayApproval == true` 时用新的 `RelayApprovalRouter`（实现
  `MachineRouting`，包装原 relay 路由器）替代直接转发：每个 `tools/call` 先按 `DirectActionProxy`
  相同的单行 JSON 协议提交审批申请（`"kind": "relayTool"`、`"machine": <机器名>`、`"tool"`、
  `"arguments"`、`"id": <UUID>`）并等待应答，批准后才调用 relay 路由器；取消同样经独立连接发送
  cancel 行；未批准不触达 relay。
- 直连机器审批逻辑不变：直连操作仍由 App 侧执行器经 SSH 执行并逐次审批（只读工具直接放行），不受本节
  开关影响。

### 7. ChatController 路由与共用准备

- `ChatController` 同时持有 `claudeService` 与 `hermesService`（都用同一 `PermissionCoordinator`；
  Hermes 服务另带 `autoApprovePermissions = !config.remoteToolsRequireApproval`）。
- `begin()` 保留现有步骤 0–8（绑定解析、直连密码前置检查、relay token 检查、helper 可执行检查、
  MCP/helper 配置文件、工作目录、环境变量）作为共用准备，差异只在：
  - MCP 配置：绑定会话两种智能体都写 `helper-config.json`，只有 Claude 需要写 `mcp-config.json`；
    本机会话两种都清理旧 helper 配置（Claude 另写空 `mcp-config.json`）。
  - 审批通道：直连绑定或（Hermes 且 `remoteToolsRequireApproval`）时启动 `DirectActionServer`
    （传入 `allowedRelayMachines` 为绑定的 relay 机器名）；helper 配置的 `requireRelayApproval`
    仅 Hermes + 该开关时写 true。
  - 可执行文件定位：按 `session.agentKind` 用 `ClaudeBinaryLocator` 或 `HermesBinaryLocator`，
    失败文案对应智能体。
  - 启动：Claude 组装 `ClaudeLaunchOptions` → `LaunchSpec`（参数与现在一致）；
    Hermes 组装 `HermesLaunchOptions`（`resumeID: session.hermesSessionID`、`mcpServers`、
    `systemPrompt`、`hasDirectMachines`、`remoteToolsRequireApproval`、`workspace`）→ `LaunchSpec`
    （空参数）。
  - 用同一事件桥（`AsyncStream<ClaudeProcessEvent>` + 单一主线程消费者）接所选服务的 `start`。
- `handle(_:)` 差异：
  - `.sessionID(id)`：按 `activeSession?.agentKind` 写入 `claudeSessionID` 或 `hermesSessionID`；
  - `.modelChanged(model)`：更新 `model`；
  - 日志来源用 `agentKind.logSource`；其余状态机、轮次结束、`actionableError` 逻辑不变。
- `send / interrupt / setModel / setPermissionMode` 路由到当前会话对应的服务；`state` 判断不变。
- `begin` 重置 `model`：Claude 取 `config.model`，Hermes 置 nil 等 `.modelChanged`。
- `shutdown` 停止当前代际对应的服务会话（记录活跃服务的令牌与类型），清理逻辑不变。
- 直连审批（Unix socket、`DirectActionApproval`、`DirectActionServer`）在 §6 扩展后两种会话共用，其余
  代码不变。

### 8. 安全与边界

- helper 配置仍为 0600、token 只在文件与 Keychain；Hermes 进程只拿到 helper 配置路径，不额外暴露 token。
- 本机会话给 Hermes 传 `mcpServers: []`：不启动 ada helper，没有 ada 远程工具。
- **Hermes 自身工具面不在 ADA 管控范围内**：用户在其 `~/.hermes/config.yaml` 配置的 MCP server 与
  Hermes 内置本地工具（终端、文件等）仍会出现在 Hermes 会话中，这是 Hermes 作为智能体自身的能力，
  与 Claude 会话能使用 Claude Code 自身工具、`~/.claude` MCP 的边界一致。ADA 能保证的是：ada 远程
  工具只在绑定会话中由随包 helper 提供，helper 只接受绑定列表内的 `machine`，直连写入/执行必须经
  App 审批，开启逐次确认时中继远程工具也必须先经 App 批准（§6）。
- 权限 fail closed：未知选项/超时/终止/撤回一律 `cancelled` 或拒绝，绝不默认放行；澄清卡片只回
  `skip`，不套用允许规则。
- 所有 JSON 解析字段用可选绑定与缺省值，无 `try!` / `as!`；单行非法 JSON 记 raw 忽略不崩溃；
  超长行按既有上限以 `.failed` 收尾。
- 原始事件与日志沿用 `SecretMasker` 掩码与截断。

## 测试

- `AgentModelsTests`：`AgentKind` 编解码；旧 `ChatSession` JSON（无 `agentKind`/`hermesSessionID`）
  解码为 `.claude` / nil；新字段往返。
- `AppConfigTests`：`defaultAgent`、`hermesBinaryPath` 缺省值与编解码往返。
- `HermesBinaryLocatorTests`：显式路径优先、候选链顺序、不可执行路径回退、版本探测解析。
- `HermesACPClientTests`：NDJSON 编解码、请求 id 关联、错误响应、通知与 agent 请求分类、
  未知方法回 `-32601`。
- `HermesEventMappingTests`：流式累积与提交（messageId 切换、tool_call 前、思考→文本、轮次结束、
  空段不提交）；映射表每一行；同一 tool id 的多次 update 只产出一个结果；`rawOutput` 字符串/对象两种
  形态；各 `stopReason`；澄清卡片回 `skip`；自动放行与权限 sheet 两种模式的选项选择优先级；
  `stopReason == "refusal"` 触发恢复回退重试一次。
- `HermesProcessServiceTests`（用可注入的假 ACP 对端或测试脚本）：握手顺序与请求载荷
  （initialize、session/new 与 session/resume 分支、绑定/本机 `mcpServers`、握手超时）；
  `session/resume` 期间的回放通知全部丢弃；恢复失败回退 `session/new` 并重发首条 prompt；
  首轮上下文块只发一次、`/` 开头文本不消耗首轮标记、焦点前缀；`interrupt` 发 `session/cancel`；
  `stop` 有界退出与未决权限回 `cancelled`。
- `AgentPromptBuilderTests`：Claude 既有 `systemPrompt` 输出逐字节不变；Hermes 上下文块语义一致且
  不写死工具前缀。
- `MCPHelperConfigTests` / `DirectActionChannelTests` / helper 测试：`requireRelayApproval` 缺省与
  往返、缺 `approvalSocket` 校验；`relayTool` 申请经审批放行/拒绝/超时/取消；未绑定机器被拒；
  `RelayApprovalRouter` 未批准不触达 relay；直连路径不变。
- `ChatControllerTests` / `AppStateTests`（既有测试文件补充）：按 `agentKind` 路由服务；
  `.sessionID` 按类型写 `claudeSessionID` / `hermesSessionID`；`.modelChanged` 更新模型；
  `createNewChat(agent:)` 写入转录；Hermes + `remoteToolsRequireApproval` 写
  `requireRelayApproval: true` 并启动审批服务；旧配置/旧转录兼容。
- 现有 Core / UI 测试全量通过，构建 ADA-controller（含 `ada-mcp` helper）。

## 改动文件清单

Core（`ADA-controller/Sources/AdaControllerCore`）：

- `Models/ChatModels.swift`：`AgentKind`；`ChatSession.agentKind`、`hermesSessionID`。
- `Models/AppConfig.swift`：`defaultAgent`、`hermesBinaryPath` 及编解码。
- `Models/ClaudeEvent.swift`：无改动（`ClaudeProcessEvent` 在 `ClaudeProcessService.swift`）。
- `Services/ClaudeProcessService.swift`：`ClaudeProcessEvent` 增加 `.modelChanged(String?)`。
- `Services/AgentPromptBuilder.swift`（新）：共用系统提示/上下文文本构造（Claude 文案不变，Hermes 文案
  不写死工具前缀）。
- `Services/ClaudeArgumentsBuilder.swift`：`systemPrompt` 委托给 `AgentPromptBuilder`。
- `Services/HermesBinaryLocator.swift`（新）。
- `Services/HermesACPClient.swift`（新）：NDJSON JSON-RPC 编解码、请求关联、权限请求回写。
- `Services/HermesProcessService.swift`（新）：进程生命周期、握手/恢复回退、流式累积与事件映射、
  权限、停止。
- `MCP/MCPHelperConfig.swift`、`Services/MCPConfigBuilder.swift`：`requireRelayApproval` 字段。
- `Services/DirectActionChannel.swift`：`DirectActionServer` 增加 `allowedRelayMachines` 与
  `relayTool` 申请处理；helper 侧新增 `RelayApprovalRouter`。
- `Services/DirectActionApproval.swift`：待审批项区分直连/中继（`DirectActionRequest` 增加机器类型
  标记/可选 machineID）；中继请求全部工具需确认。
- `Sources/ada-mcp/AdaMCPMain.swift`：`requireRelayApproval` 时用 `RelayApprovalRouter` 包装 relay。

UI（`ADA-controller/Sources/AdaControllerUI`）：

- `AppState.swift`：总是弹新建 sheet；`createNewChat(agent:)`；会话日志标识。
- `ChatController.swift`：双服务路由、准备流程分支、`.sessionID`/`.modelChanged` 处理、审批服务扩展、
  文案。
- `Views/NewChatSheet.swift`：智能体选择。
- `Views/ComposerView.swift`、`Views/ChatView.swift`：动态智能体名。
- `Views/SidebarView.swift`：会话智能体标签。
- `Views/PermissionSheetView.swift`（如需显示直连/中继标识）。
- `Settings/SettingsView.swift`（`SettingsDraft`）、`Settings/AgentSettingsTab.swift`：默认智能体、
  Hermes CLI 路径与检测。

测试（`ADA-controller/Tests/AdaControllerCoreTests` 及既有 UI 测试）：上述新增/补充用例。

## 留给实施者

- 侧栏智能体标签与新建 sheet 智能体选择控件的具体样式（沿用现有胶囊徽章与 Picker 风格即可）。
- Hermes `title` 为空时工具名的回退展示细节（按映射表规则即可）。
- `plan` / `usage_update` 将来是否呈现为任务面板或用量信息（本次仅进原始事件面板）。
- Hermes 模型切换尚无 UI 入口；`session/set_model` 已接通以便后续加模型选择器。
- `session_info_update` 中的标题是否回写 ADA 会话标题（本次仅进原始事件面板）。
