# 会话日志保存 Implementation Plan

> **For agentic workers:** Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 控制端按会话保存完整 Markdown 日志，支持 400KB 自动轮转、手动保存、进度条与退出落盘。

**Architecture:** `AdaControllerCore` 新增纯格式化工具 `SessionLogMarkdown` 与 `@MainActor` 服务 `SessionLogService`（目录、`log.md`、分片文件、字节计数、轮转定时器、flush）；`ChatController` 驱动它并向 `ComposerView` 暴露进度；设置项 `sessionLogPath` 走现有 `AppConfig`/`SettingsDraft`/`ConfigStore` 链路。

**Tech Stack:** Swift 5，SwiftUI/AppKit，Combine，XCTest，XcodeGen/Xcode。

**Spec:** `docs/superpowers/specs/2026-12-15-session-log-design.md`

## Global Constraints

- 400 KB 阈值 = 409600 字节（UTF-8）；超过才轮转。
- 自动轮转条件：`currentFileSize > 409600 && !isTurnActive && now - lastActivityAt >= 60s`。
- 进度条：<75% 蓝、75%–95% 橙、95%–100% 红、>100% 深红；100% 宽度 = 409600 字节。
- 日志路径为空不启用；非空必须绝对路径或 `~` 开头且无控制字符。
- 只改 `ADA-controller`，不改 relay/agent。

## Review Focus

- 源消息含 ``` 围栏时不得破坏 Markdown 结构（动态围栏长度）。
- 同一秒内多次轮转不得覆盖已有分片（追加 `-2` 等后缀）。
- 轮转前已写入内容不能出现在新分片；新分片句柄被后续写入复用。
- 退出/切换会话时文件句柄同步关闭，`log.md` 最后修改时间为落盘时间。
- 写入日志失败不得阻塞聊天流程，只记录错误。

---

### Task 1: Markdown 格式化

**Files:** Create `ADA-controller/Sources/AdaControllerCore/Services/SessionLogMarkdown.swift`、`ADA-controller/Tests/AdaControllerCoreTests/SessionLogMarkdownTests.swift`

**Interfaces:** `SessionLogMarkdown.entry(for: ChatMessage) -> String`，覆盖七类 `ChatMessage.Kind`，`yyyy-MM-dd HH:mm:ss` 本地时间，动态围栏。

- [ ] 写失败测试（断言七类标题、错误标记、成本耗时、含反引号代码内容围栏），运行确认失败。
- [ ] 实现格式化，运行测试通过。

### Task 2: SessionLogService

**Files:** Create `SessionLogService.swift`、`SessionLogServiceTests.swift`

**Interfaces:** `@MainActor final class SessionLogService: ObservableObject`
- `static let maxSessionFileBytes: Int64 = 409600`、`idleRotationInterval: TimeInterval = 60`
- `@Published private(set) var currentFileSize: Int64`、`isActive: Bool`
- `private(set) var directoryName: String?`
- `init(clock:, startTimer: Bool = true, rotationCheckInterval: TimeInterval = 5)`
- `beginSession(_ session: ChatSession, logPath: String?)`
- `append(_ message: ChatMessage, title: String, boundMachines: [String])`
- `updateTitle(_ title: String, boundMachines: [String])`
- `setTurnActive(_ active: Bool)`
- `checkForRotation(date: Date? = nil)`
- `manualRotate()`
- `flush()`
- `finishSession()`
- `errorHandler: (@MainActor (String) -> Void)?`

- [ ] 写测试：禁用路径不建目录；启用建目录/`log.md`/初始分片；追加七类字节计数与内容；`log.md` 元数据更新；自动轮转边界（32768 不转、32769+空闲 60s 转、忙碌不转）；手动轮转只写新分片；冲突后缀；恢复续写最新分片；flush/关闭后内容完整。
- [ ] 实现服务，测试通过。

### Task 3: 配置与设置界面

**Files:** Modify `AppConfig.swift`、`ConfigStore.swift`、`SettingsView.swift`、`GeneralSettingsTab.swift`、`ChatModels.swift`（可选 `sessionLogDirectory`）；测试 `ConfigStoreTests.swift`、相关 UI 单测。

**Interfaces:** `AppConfig.sessionLogPath: String?`、`ChatSession.sessionLogDirectory: String?`；ConfigStore 校验非空路径必须 `/` 或 `~` 开头且无控制字符。

- [ ] 写失败测试：配置往返、合法/非法路径校验、SettingsDraft 校验与保存。
- [ ] 实现配置字段与设置页「会话日志」组（路径输入框 + 选择目录按钮 + 说明）。
- [ ] 测试通过。

### Task 4: 接入会话生命周期

**Files:** Modify `ChatController.swift`、`AppState.swift`、`AppDelegate.swift`

**Interfaces:** ChatController 持有 `public let sessionLog: SessionLogService`；`acceptUserMessage`/事件新增消息调用 `append`；`updateSessionTitle` 调用 `updateTitle`；`isTurnActive` 同步 `setTurnActive`；`begin` 调用 `beginSession` 并回写 `sessionLogDirectory` 到会话转录；`shutdown`/`reset` 调 `flush`/`finishSession`；AppState.shutdown 末尾 flush；`hasActiveWork` 覆盖活动日志。

- [ ] 接入后跑现有 Core/UI 单测与编译。

### Task 5: 输入框进度条与保存按钮

**Files:** Modify `ComposerView.swift`

**Interfaces:** `SessionLogBar` 观察 `chat.sessionLog`，3pt 细线占满输入框宽度，颜色阈值，tooltip，右侧保存按钮（`accessibilityIdentifier("session-log-save-button")`）调用 `manualRotate()`；仅 `isActive` 时显示。

- [ ] 实现并通过构建；跑全量 Core/UIUnitTests。
