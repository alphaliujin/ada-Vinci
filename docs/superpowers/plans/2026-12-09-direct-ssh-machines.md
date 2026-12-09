# ADA-controller「直连被控机」Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 即使没有 relay token，用户也可以在侧栏点击「直连被控机」，用密码或系统 SSH 身份登录 Linux/macOS 主机；只有登录成功的机器才会入列，并可在新会话中选择。

**Architecture:** App 管理 SSH 身份、已验证的主机和直连状态；relay 机器继续使用既有监控和路由。会话保存机器来源和稳定 ID；对于聊天发起的直连操作，helper 只提交请求，App 展示实际目标与操作内容，由用户逐次批准后才执行。

**Tech Stack:** macOS 14+、Swift 5 语言模式、SwiftUI、Foundation、Security/Keychain、系统 OpenSSH、XcodeGen、XCTest。保持 Universal，不增加第三方依赖。

**Spec:** [2026-12-09-direct-ssh-machines-design.md](../specs/2026-12-09-direct-ssh-machines-design.md)。原设计已批准；以下三处调整需随**本计划**复核，不视作用户已经同意：

1. **密码不交给聊天 helper。** 启动聊天不需要把 SSH 密码复制到会话 JSON；直连认证由 App 持有，日志和转录也不含密码。
2. **绑定主机不等于批准操作。** 登录和后台状态检查无需反复确认；聊天提出的十类操作逐次在 App 内确认，不继承 relay 工具默认自动放行的规则。这个约束保护应用提供的直连通道，不宣称隔离用户自己的终端。
3. **已删除的直连绑定绝不回退到 relay。** 旧转录只可能来自本机或 relay，照旧解码；新转录显式保存直连主机 UUID。这样既兼容旧会话，也不会把同名的新机器当成旧机器。

## Global Constraints

- 只改 `ADA-controller`，不改 `protocol.md`、relay、AdaLocal、任何平台的 agent；不要求远端安装软件。不做终端仿真、端口转发或自动发现。
- 首次连接区分新主机与主机密钥变化；变化时直接拒绝，不覆盖记录，不继续尝试密码。仅支持 Linux、Darwin；Windows 返回「暂不支持 Windows 直连」。
- 保留密钥/ssh-agent 认证与密码输入；只有验证成功后才持久化。目录 0700、非敏感配置 0600；不能用文件权限代替密码隔离。
- 每 15 秒检查已登记的主机；同一时刻总计最多 3 个探活，每台 8 秒超时。手动刷新和定时刷新共享在途任务；不向未登记机器或 relay 发送直连探测。
- 既有 relay-only 会话、旧配置、空本机会话和已有核心测试不得退化。测试使用临时目录、内存钥匙串、可控时钟和假 SSH，不读真实密码、不联系生产 relay。

## Review Focus

| 容易漏掉的情况 | 必须观察到的结果 | 任务 |
|---|---|---|
| 设置窗口先打开，侧栏随后添加或删除主机，再保存旧草稿 | 新主机不消失，已删除主机不复活 | 1、4 |
| SSH 已返回成功，但用户在回包前取消；或此时持久化失败 | 不入列、不误报成功、不遗留可用密码 | 2 |
| 主机密钥变化或密码错误，定时刷新恰好启动 | 不放行、不连试密码；提示配置问题而非普通掉线 | 2、3 |
| 旧会话的直连主机删除后同名重建，甚至换成 relay 主机 | 旧会话提示目标已移除，两种传输均不发起操作 | 5 |
| 工具审批超时、被撤回、会话切换，或批准后重放/替换参数 | 不执行；一次批准只对应一个目标和一份不可变参数 | 6、7 |

---

## 改动地图与验证方式

下文路径均相对 `ADA-controller/`。现有控制点是 `SidebarView.swift:28`（状态卡与机器列表之间）、`SettingsView.swift:198`（从草稿重新构造整个配置）、`ChatController.swift:163`（按名字绑定及 token 前置检查）、`ClaudeArgumentsBuilder.swift:98`（全局工具放行）、`AdaMCPMain.swift:51`（helper 总是装配 relay）。`project.yml:112` 的测试目标只依赖 Core，不应把 SwiftUI 测试塞进它。

| 改动区域 | 职责和文件 |
|---|---|
| 配置与登记 | 新建 `Sources/AdaControllerCore/Models/DirectMachine.swift`；修改 `Models/AppConfig.swift`、`Services/ConfigStore.swift`、`Services/SecretStore.swift`（均位于 `Sources/AdaControllerCore/`） |
| 认证与状态 | 新建 `Sources/AdaControllerCore/Services/DirectLoginService.swift`、`DirectMonitorService.swift`（同目录）；`AppState` 负责组合，不另存一份机器清单 |
| 用户界面 | `Sources/AdaControllerUI/AppState.swift`、`Views/SidebarView.swift`、新建 `Views/DirectConnectSheet.swift`、`Settings/SettingsView.swift`、`Settings/MachinesSettingsTab.swift`、`Views/NewChatSheet.swift`、`Views/MainWindowView.swift` |
| 会话身份 | `Sources/AdaControllerCore/Models/ChatModels.swift`、新建 `Services/SessionBinding.swift`、`Sources/AdaControllerUI/ChatController.swift` |
| 逐次确认与工具结果 | 新建 Core 的 `Services/DirectActionApproval.swift`、`Services/DirectActionResult.swift`；修改 `MCP/MCPHelperConfig.swift`、`MCP/MCPServer.swift`、`Services/MCPConfigBuilder.swift`、`Services/ClaudeArgumentsBuilder.swift`、`Sources/ada-mcp/AdaMCPMain.swift`；在 App 的权限面板呈现直连请求 |
| 验证 | 逻辑测试放在 `Tests/AdaControllerCoreTests/`；新增最小 `AdaControllerUITests` UI 测试目标并登记到 `project.yml`；更新 `README.md` 手工验收表 |

**运行约定**（实施时，从仓库根目录）：先用 `xcodegen generate --spec ADA-controller/project.yml` 纳入新文件，再运行下列命令。任务中写「定向：类名」表示在此命令末尾追加 `-only-testing:AdaControllerCoreTests/类名`；完整回归不加过滤。每项先确认失败落在指定断言或缺失的新接口，再实现并跑到通过。若只出现依赖或签名错误，不算得到预期失败。

```bash
xcodebuild -project ADA-controller/ADA-controller.xcodeproj -scheme AdaControllerApp -configuration Debug -destination 'platform=macOS' -derivedDataPath build/ada-controller test
```

里程碑一（1–4）独立交付「登录成功即入列」；里程碑二（5–7）再交付会话绑定和经确认的操作。每项是独立评审点；未要求提交时只保留工作区改动。

### Task 1：配置可升级，设置保存不吞机器

**接口与文件：** `DirectMachine` 只含 `id: UUID, name: String, host: String, port: Int?, user: String?, identityFile: String?, usesPassword: Bool`。新增 `AppConfig.directMachines: [DirectMachine]`、`SecretAccounts.directSSHPassword(id: UUID) -> String`。修改改动地图中的配置文件和 `SettingsView.swift`；测试 `ConfigStoreTests.swift`、`SecretStoreTests.swift`。

- [ ] 写失败测试 `testLegacyConfigDecodesWithNoDirectMachines`（旧 JSON → `[]`）、`testDirectMachineRoundTripContainsNoCredential`（断言编码键集合）、`testRejectsDuplicateIDOrNameAcrossTransports`、`testPortBounds`（1、65535 合法；0、65536 非法）。定向：`ConfigStoreTests`。
- [ ] 旧配置用 `decodeIfPresent`；显示名称按现有机器名去首尾空白后全局唯一；UUID 不重复。密码账户名为 `direct-ssh-password.` 加小写 UUID。host、user、端口和身份文件作为独立输入校验，拒绝选项形态、控制字符和非法端口；保留 IPv6 和含空格的身份文件路径。
- [ ] 将 `SettingsDraft.makeConfig()` 改为应用到**保存瞬间**的配置 `makeConfig(preserving current: AppConfig) -> AppConfig`，只覆盖草稿实际管理的字段；不把直连机数组复制进普通设置草稿。`ConfigStoreTests`、`SecretStoreTests` 转绿；跨窗口行为由任务 4 验证。

### Task 2：验证 SSH 成功后才登记

**接口与文件：** 新建 `DirectLoginService.swift`。认证检查只向登记流程暴露 `verify(_ machine: DirectMachine, password: String?) async throws -> DirectPlatform`，`DirectPlatform` 只含 `.linux`、`.darwin`；它不是接受任意命令的公共接口。`AppState.addDirectMachine(_:password:) async throws` 调用该服务。测试 `DirectLoginServiceTests.swift`。

- [ ] 先用假认证端写 `testWrongPasswordWritesNothing`、`testChangedHostKeyNeverRequestsPassword`、`testCancelledVerificationIgnoresLateSuccess`、`testConfigSaveFailureRemovesNewSecret`；分别检查配置、钥匙串、状态事件，而不只检查返回值。定向：`DirectLoginServiceTests`。
- [ ] 生产实现使用系统 SSH，独立传参；系统身份、身份文件与密码三种输入共享同一次主机校验。只用固定的只读平台检查判断登录结果；鉴权失败不能触发 Windows 二次登录。首次信任在界面说明指纹，用户取消即结束；后台检查不得新增主机信任。明确区分认证拒绝、主机密钥冲突、超时、平台不支持。密码不得进入 argv、通用环境变量、磁盘临时脚本或会话配置；密码挑战与主机指纹确认分别处理。
- [ ] 在认证前和持久化前分别检查名称与当前配置；取消的尝试不能提交。使用密码时先写该新 UUID 对应的 Keychain 项，再原子保存配置；失败回滚该项，清理失败需报告，不能显示成功。两者成功后才发布「直连 · 在线」。用标记密码断言日志、配置和错误均不含标记，再跑定向测试。

### Task 3：无中转的状态刷新与删除

**接口与文件：** 新建 `DirectMonitorService.swift`。`snapshots() -> AsyncStream<[MachineStatus]>`、`refreshNow() async`、`stop() async`；注入固定检查和时钟。`AppState` 合并 relay 行与直连行，按各自配置顺序显示；`removeDirectMachine(id: UUID) async throws` 同时撤销该身份。测试 `DirectMonitorServiceTests.swift`。

- [ ] 写 `testManualRefreshSharesScheduledProbe`（4 台、两个重叠刷新，峰值 ≤ 3）、`testDeadlineAndFailureStates`（8 秒超时 → 离线，鉴权/密钥冲突 → 未知）、`testDeleteDropsLateSnapshot`、`testStopFinishesStream`；假时钟推进 15 秒，不使用实际等待。定向：`DirectMonitorServiceTests`。
- [ ] 只检查已登记 ID；认证异常暂停该机的自动重试，明确的用户重新验证后才恢复。删除先使 ID 失效并取消待处理请求，再清配置和钥匙串；持久化失败显示可重试状态，不能报告已删除。移除或退出后丢弃旧代际结果。停止直连服务不停止 relay，反之亦然。
- [ ] 覆盖 relay 未启动、relay 已连接、两者同时工作的状态合并；仅直连且无 token 时不显示「缺 relay token」，但不得清掉损坏配置等其他错误。以上测试通过后交付。

### Task 4：红框按钮、登录表单和侧栏列表

**文件：** `SidebarView.swift`、新建 `DirectConnectSheet.swift`、`AppState.swift`、`SettingsView.swift`、`MachinesSettingsTab.swift`、`project.yml`、新建 `Tests/AdaControllerUITests/DirectConnectUITests.swift`。UI 仅消费任务 2、3 的动作和结果。

- [ ] 用隔离的数据目录、假认证端、内存 Keychain 建立 UI 测试启动方式，仅在测试构建使用；禁止连接真实网络。先写 `testSuccessfulLoginWithoutRelayAddsOneRow`、`testFailureKeepsSheetAndCancelLeavesListEmpty`、`testStaleSettingsSavePreservesDirectHosts`。定向：`-only-testing:AdaControllerUITests/DirectConnectUITests`。
- [ ] 在 relay 卡片下、机器标题上放独立的「直连被控机」按钮，不改变卡片原有点击行为。表单包含显示名（默认主机）、地址、端口、用户名、身份文件和密码；认证中禁止重复提交，取消仍可用。失败保留非敏感字段；成功关闭表单，侧栏新增一行并标注「直连」。
- [ ] 设置页复用同一表单；直连列表的添加、确认删除即时生效，与普通设置的「保存」语义区分。测试「设置已打开→侧栏添加→保存设置」和反向的删除场景；测试回车、Esc、重复点击、VoiceOver 标签。人工以截图中的窗口大小检查按钮位置，不以编译成功代替看过界面。

### Task 5：固定会话身份，纯直连不依赖 token

**接口与文件：** 在 `ChatModels.swift` 增加 `directBindings: [String: UUID]`（旧数据缺省 `[:]`），保留 `boundMachines` 的既有顺序和标题。新增 `SessionBinding.resolve(session: ChatSession, config: AppConfig) throws -> SessionBinding`，产生 `relayNames: [String]` 与 `directIDs: [UUID]`。修改 `NewChatSheet.swift`、`ChatController.swift`、`AppState.swift`。测试 `SessionBindingTests.swift`、`TranscriptStoreTests.swift`。

- [ ] 写 `testDirectOnlyNeedsNoRelayToken`、`testMixedBindingRequiresRelayToken`、`testLocalSessionStartsNoHelper`、`testLegacyBindingRemainsRelay`、`testDeletedDirectIDCannotResolveToEitherSameNamedHost`。最后一项同时放入同名 relay 或新 UUID 的直连机作为反例，断言没有连接尝试。定向：`SessionBindingTests`。
- [ ] 新建窗口列出两类主机并标来源；未选仍为本机。新会话保存所选直连 UUID；恢复只按既存来源解析。直连身份缺失或 Keychain 无法读取时列出名称与恢复办法，不把它变成 relay 目的地，也不把会话悄悄缩为本机。
- [ ] token 检查只看 `relayNames`。纯直连会话不启动 relay 连接；混合会话保留 relay 的前置条件。运行上述定向测试、`TranscriptStoreTests`；往返序列化后验证同一 UUID，老转录可恢复。

### Task 6：把用户的一次批准绑定到一次直连操作

**接口与文件：** 新建 `DirectActionApproval.swift`（App 内的待确认请求与取消）、修改 `MainWindowView.swift`、`PermissionSheetView.swift`、`MCPHelperConfig.swift`、`MCPConfigBuilder.swift`、`MCPServer.swift`、`AdaMCPMain.swift`、`ClaudeArgumentsBuilder.swift`。测试 `DirectActionApprovalTests.swift`、`MCPHelperConfigTests.swift`、`ClaudeArgumentsBuilderTests.swift`。不改变已有 relay-only 的权限语义。

- [ ] 先用记录调用次数的假执行器写 `testRequestAloneDoesNotExecute`、`testApprovalIsSingleUse`、`testChangedArgumentsNeedNewApproval`、`testSessionSwitchAndRevocationRejectPending`、`testBypassOrSessionRuleCannotAuthorizeDirectAction`。断言拒绝/超时（60 秒）为零次执行，明确点击后恰好一次；同名主机、不同会话的批准无效。定向：`DirectActionApprovalTests`。
- [ ] helper 仅向当前 App 会话提交请求，不能替用户批准；会话级本地 IPC 只接受当前会话的请求，关闭即失效，不开网络监听。App 校验绑定，生成请求 ID 并保存不可变的主机 UUID、工具名和完整参数。批准 UI 显示目标、操作和参数（写入/编辑可检查完整内容），仅有「允许这一次 / 拒绝」。UI 只回传请求 ID，不能替换参数；过期、移除、会话结束和无窗口时均拒绝。执行前再检查该 UUID 仍有效。
- [ ] 在 `DirectActionApproval.swift` 定义 `ApprovedDirectAction`，构造仅限该文件；持有请求 ID、会话 ID、机器 UUID、工具名及展示给用户的参数字节。`approveOnce(requestID: UUID) -> ApprovedDirectAction?` 只供 App 的原生交互回调使用。测试目标用同样的申请/确认流程，不加免审批的测试后门。用可控时钟验证，例如：

  ```swift
  func testApprovalCannotBeReplayed() async throws {
      let gate = DirectActionApproval()
      let id = try await gate.submit(sessionID: UUID(), machineID: UUID(),
                                     tool: "system_info", arguments: Data("{}".utf8))
      let first = await gate.approveOnce(requestID: id)
      let replay = await gate.approveOnce(requestID: id)
      XCTAssertNotNil(first)
      XCTAssertNil(replay)
  }
  ```

- [ ] 密码、私钥内容不进入 helper 配置、IPC、转录或日志。纯 relay 配置仍编码原有三个键，保留 `MCPHelperConfigTests.testHelperConfigRoundTrip` 的断言；专测新直连配置不含凭据，纯直连不构造 relay；本机既不启动 helper 也不创建审批通道。会话内通用工具 allow 规则不能替代 App 内实际批准。运行本任务三组测试。

### Task 7：工具结果兼容与端到端验收

**文件：** 新建 `DirectActionResult.swift`、`Tests/AdaControllerCoreTests/DirectActionContractTests.swift`；扩展 `MCPServerTests.swift`、`DirectConnectUITests.swift` 与 `README.md`。**前置：任务 6 的拒绝路径已通过。** 直连工具只消费 App 已批准的那一次操作；后台探活只走任务 2 的固定检查接口。

- [ ] 以 Linux/Darwin 两套本地 fixture 钉住协议结果；成功和失败均须覆盖，不以工具名出现在清单中代替可用性。定向：`DirectActionContractTests`。

  | 操作 | 核心断言 |
  |---|---|
  | `exec` | 区分命令非零退出和连接失败；stdout/stderr 分流，合计 16 MiB 后报告 `truncated`；取消后不宣称已验证远端进程终止 |
  | `file_read`、`file_write` | 页大小缺省 262144，读上限 32 MiB，偏移越过 EOF 返回空数据；空写入合法，字节数准确；写已有文件不意外改变其权限 |
  | `file_edit` | 只接受唯一匹配；零次或多次返回 -32002，文件未变；超过 32 MiB 不编辑 |
  | `file_list`、`file_stat`、`file_delete` | 有空格的名字完整，UTC 时间和 mode 符合既有契约；非空目录拒绝删除，链接不误删目标。无法无歧义解析的名称拒绝，不操作另一项 |
  | `process_list`、`process_kill`、`system_info` | PID 和内存单位正确；PID 非正数不得派发；host、os、arch、loadAvg、uptimeSec 字段与既有契约一致 |

- [ ] 在 App 侧新增 `Sources/AdaControllerCore/Services/ApprovedDirectActionService.swift`。入口 `perform(_ action: ApprovedDirectAction) async throws -> DirectActionResult` 只接受任务 6 通过 UI 确认后一次性交付的不可变操作；对 helper 不暴露该类型的构造或通用执行接口。按上表分组接入 Linux/macOS 的交互式管理操作，每组都用同一组 fixture 比较两端结果。区分固定的后台探活与前台用户操作，前者不得调用此入口。
- [ ] 实现按工具区分的结果归一化，使用 `internal/execengine` 的现有测试当对照，而不改 Go 实现。连接/认证错误、拒绝、取消不伪装成成功的 JSON；每项输入只对应一个已批准的目标。用假目标跑十项，不对工作机文件或进程做破坏性测试。
- [ ] 端到端恢复：纯直连无 token → 登录成功入列 → 绑定 → 拒绝一次只读检查（不执行）→ 允许一次（显示结果）→ 删除主机 → 重开旧会话（不能重连）。混合会话另外验证直连失败不拨 relay、relay 断开不影响直连状态。添加一条 UI 用例覆盖权限 sheet 与连接 sheet 不同时抢占焦点。
- [ ] 跑完整 `xcodebuild … test`，再按 `ADA-controller/README.md` 构建并启动原生 App；用经用户指定的 Linux/macOS 测试主机分别完成人工登录、拔网、恢复和删除检查。没有 Windows 实机或没有可交互 GUI 时，README 记录为「未验证」，不标通过。

**交付判据：** 在没有 relay token 的干净环境中，用户仅通过红框位置的按钮即可完成登录并看到直连主机；失败或取消不入列。绑定、重启和删除都不会改变操作的真实目标，用户没有批准的直连操作没有副作用。结果报告分开列出单测、原生 UI 和实机检查；本计划本身不代表任何一项已经实现或通过。
