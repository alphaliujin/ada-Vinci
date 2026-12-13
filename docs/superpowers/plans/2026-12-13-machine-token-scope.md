# 被控端 Token 导入与可见性收敛 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 让控制端必须先导入被控机的 `A-` token，才能通过 relay 发现并控制该 token 对应的机器。

**Architecture:** 控制端把导入的原始 token 只存 Keychain，计算 SHA-256 后随 client 注册事件和发现请求头发送；relay 按注册时记录的 `machineEntry.tokenHash` 过滤发现结果并在 OPEN 时校验，未授权一律返回 `0x0001 UNKNOWN_MACHINE`。默认 `scoped` 强制，`all` 仅供回滚。

**Tech Stack:** Go 1.27.5（relay + 内部协议）、Swift 6 / CryptoKit（AdaCore、ADA-controller、AdaLocal）、XcodeGen 工程。

**Spec:** `docs/superpowers/specs/2026-12-13-machine-token-scope-design.md`

## Global Constraints

- relay 默认 `access.machine_visibility: scoped`；只接受 `scoped | all`。
- 哈希算法固定：对 `trim` 后的原始 token 做 SHA-256，输出 64 位小写 hex；每连接/每请求最多 256 项。
- 未授权 OPEN 必须返回 `0x0001 UNKNOWN_MACHINE`，不得使用 `0x0002 UNAUTHORIZED`。
- `all` 模式完全忽略哈希字段/请求头，包括非法和超限内容。
- 原始 `A-` token 只允许出现在：控制端 Keychain、AdaLocal 0600 配置文件。不得进入
  `config.json`、日志、错误消息、界面展示或 helper 配置（helper 只放哈希）。
- 哈希列表同样视为敏感能力标识，不得写入日志或界面。
- 不新增第三方依赖（Swift 使用 CryptoKit）。
- 每个任务先写失败测试，再实现，测试通过后单独提交。
- 旧控制端在 `scoped` 模式下看不到机器是预期行为；升级顺序见 spec §4.7。

## Review Focus

- **无哈希的新 client（含旧客户端）**：`scoped` 下发现返回空清单、OPEN 被拒绝，但连接与
  心跳本身正常；admin 仪表盘仍显示全部机器。→ Task 3/4。
- **多台机器共用一个 token**：导入一次后全部可见，且都能被 OPEN；不同 token 的机器
  完全不可见、不可控。→ Task 3/4。
- **未授权 OPEN 针对一台确实在线的机器**：客户端收到的原因码与离线完全相同
  （`0x0001`），且不占用每 agent/全局通道配额。→ Task 4。
- **Keychain 中损坏或超过 256 项的导入列表**：界面显示可操作错误、不启动监控，
  不静默截断，也不把原始 token 带进错误消息。→ Task 7/8。
- **`all` 回滚模式收到非法哈希**：仍能连接并按旧行为看到全部机器，不被坏列表挡住。→ Task 2/4。

---

### Task 0: 提交已批准的设计文档

**Files:**
- Create: `docs/superpowers/specs/2026-12-13-machine-token-scope-design.md`（已存在）
- Create: `docs/superpowers/plans/2026-12-13-machine-token-scope.md`（本文件）

**Interfaces:**
- Consumes: 无
- Produces: 已评审的 spec 与 plan 进入仓库，后续任务引用它们。

- [ ] **Step 1: 提交设计与计划文档**

```bash
git add docs/superpowers/specs/2026-12-13-machine-token-scope-design.md docs/superpowers/plans/2026-12-13-machine-token-scope.md
git commit -m "docs: 增加被控端 token 导入与可见性收敛设计与计划"
```

---

### Task 1: Swift 共享 token 哈希与校验

**Files:**
- Create: `AdaCore/Sources/AdaProtocol/MachineTokenScope.swift`
- Test: `AdaCore/Tests/AdaProtocolTests/MachineTokenScopeTests.swift`

**Interfaces:**
- Consumes: 无
- Produces:
  - `MachineTokenScope.maxTokens: Int = 256`
  - `MachineTokenScope.headerName: String = "X-Ada-Machine-Token-Hashes"`
  - `MachineTokenScope.isValidToken(_ raw: String) -> Bool`（trim 后 `A-` 前缀且 UTF-8 长度 ≥ 16）
  - `MachineTokenScope.hash(_ token: String) -> String`（trim 后 SHA-256，小写 hex）
  - `MachineTokenScope.hashes(_ tokens: [String]) -> [String]`（trim、去重、保持首次出现顺序）

- [ ] **Step 1: 写失败测试**

断言：
- `hash("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"`
- `hash("  abc  ")` 与 `hash("abc")` 相同。
- `isValidToken("A-0123456789abcdef") == true`；空串、`C-...`、`a-...`、过短均为 false。
- `hashes([" A-x... ", "A-x...", "A-y..."])` 去空白并按首次出现去重。
- `maxTokens == 256`，`headerName` 常量值正确。

Run: `cd AdaCore && swift test --filter MachineTokenScopeTests`
Expected: FAIL（类型不存在）。

- [ ] **Step 2: 实现 `MachineTokenScope`**

使用 `Foundation` + `CryptoKit`；hex 用 `String(format: "%02x", $0)`。`isValidToken`
不要求 hex 字符，只要求 `A-` 前缀和长度下限，与 relay 现有静态 token 校验一致。

- [ ] **Step 3: 运行测试**

Run: `cd AdaCore && swift test --filter MachineTokenScopeTests`
Expected: PASS。

- [ ] **Step 4: 提交**

```bash
git add AdaCore/Sources/AdaProtocol/MachineTokenScope.swift AdaCore/Tests/AdaProtocolTests/MachineTokenScopeTests.swift
git commit -m "feat(protocol): 增加被控端 token 哈希与校验工具"
```

---

### Task 2: relay `access.machine_visibility` 配置与静态 token 去重

**Files:**
- Modify: `relay/config.go`（`Config`、`applyDefaults`、`Validate`）
- Modify: `relay/main.go`（`all` 模式启动警告）
- Test: `relay/config_test.go`
- Modify: `relay.example.yaml`

**Interfaces:**
- Consumes: 无
- Produces:
  - `type AccessConfig struct { MachineVisibility string \`yaml:"machine_visibility"\` }`
  - `Config.Access AccessConfig`
  - 包内常量 `machineVisibilityScoped = "scoped"`、`machineVisibilityAll = "all"`
  - 默认值：空字符串填 `scoped`

- [ ] **Step 1: 写失败测试**

新增：
- `TestConfigMachineVisibilityDefaults`：未写 `access` 时 `cfg.Access.MachineVisibility == "scoped"`。
- `TestConfigMachineVisibilityInvalid`：`access.machine_visibility: weird` 报错含 `machine_visibility`。
- `TestConfigMachineVisibilityAll`：显式 `all` 通过。
- `TestConfigRejectsDuplicateStaticMachineTokens`：`auth.machines` 两个不同分组名使用同一 token 值 → 报错含 `重复`。

Run: `go test ./relay -run 'TestConfigMachineVisibility|TestConfigRejectsDuplicateStaticMachineTokens' -count=1`
Expected: FAIL。

- [ ] **Step 2: 实现配置字段、默认值与校验**

`applyDefaults` 为空时填 `scoped`。`Validate` 在 `switch c.Access.MachineVisibility`
中拒绝其他值。静态 token 去重：遍历 `c.Auth.Machines`，`map[token]name`；同一 token
出现在不同 key 下时 `add("auth.machines 中 token 重复（%s 与 %s）", ...)`；错误消息不得
输出 token 值，只输出分组名。

在 `relay/main.go` 创建 logger 后：若 `cfg.Access.MachineVisibility ==
machineVisibilityAll`，记录 `log.Warn("machine_visibility=all：忽略控制端导入的被控端 token")`。

- [ ] **Step 3: 更新 `relay.example.yaml`**

在 `limits` 前增加：

```yaml
# 控制端可见性：scoped（默认，必须导入被控端 token）| all（仅灰度回滚）
access:
  machine_visibility: scoped
```

- [ ] **Step 4: 运行测试**

Run: `go test ./relay -run 'TestConfig' -count=1`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add relay/config.go relay/main.go relay/config_test.go relay.example.yaml
git commit -m "feat(relay): 增加机器可见性配置并拒绝重复静态 token"
```

---

### Task 3: relay 哈希解析、发现过滤与可见机器快照

**Files:**
- Create: `relay/machinescope.go`
- Modify: `relay/registry.go`（新增 `VisibleMachines`）
- Modify: `relay/discovery.go`
- Modify: `relay/harness_test.go`（测试配置默认 `all`，新增第二台测试机器常量）
- Test: `relay/machinescope_test.go`
- Test: `relay/discovery_test.go`

**Interfaces:**
- Consumes: Task 2 的 `machineVisibilityScoped` / `machineVisibilityAll` / `Config.Access`。
- Produces:
  - `const machineTokenHashesHeader = "X-Ada-Machine-Token-Hashes"`
  - `const maxMachineTokenHashes = 256`
  - `var errInvalidMachineTokenHashes = errors.New("relay: 机器 token 哈希列表非法")`
  - `func parseMachineTokenHashes(values []string) (map[string]struct{}, error)`
  - `func validateMachineTokenHashes(list []string) (map[string]struct{}, error)`
  - `func (r *Registry) VisibleMachines(allowed map[string]struct{}) []MachineInfo`

- [ ] **Step 0: 调整测试基线**

在 `harness_test.go`：
- `testConfig()` 增加 `Access: AccessConfig{MachineVisibility: machineVisibilityAll}`，
  让既有测试保持旧行为；需要 scoped 的用例用
  `startRelay(t, func(c *Config) { c.Access.MachineVisibility = machineVisibilityScoped })`。
- 新增 `testOtherMachineName = "other-server"`、`testOtherMachineToken =
  "A-other-token-0123456789abcdef"`，并加入 `Auth.Machines`。

这样避免逐个修改既有 OPEN/发现测试，同时生产默认仍由 `LoadConfig` 测试覆盖。

- [ ] **Step 1: 写解析器失败测试**

`TestParseMachineTokenHashes`：空输入 → 空 map；`"abc,def"` 按逗号拆分；带空白的
合法 64 位 hex 通过；大写 hex、长度 63、非 hex、257 项 → `errInvalidMachineTokenHashes`。
`TestValidateMachineTokenHashes`：`[]string` 版本行为一致；重复项允许并被 map 折叠。

Run: `go test ./relay -run 'TestParseMachineTokenHashes|TestValidateMachineTokenHashes' -count=1`
Expected: FAIL。

- [ ] **Step 2: 实现 `relay/machinescope.go`**

header 解析先把 `values` 用 `,` 连接再拆分；每项 `strings.TrimSpace`；空项忽略；
非空项必须匹配 `^[0-9a-f]{64}$`；超过 256 个非空项报错。register 的 `[]string`
版本复用同一校验循环。

- [ ] **Step 3: 写发现过滤失败测试**

在 `discovery_test.go` 中：
- `TestDiscoveryScopedFiltersByImportedHash`：两台 agent 分别用 `testMachineToken` 与
  `testOtherMachineToken`；请求头只带前者哈希 → 只返回前者。
- `TestDiscoveryScopedMissingHeaderReturnsNone`：不发头 → `machines` 为空。
- `TestDiscoveryScopedSharedTokenReturnsAll`：两台 agent 同 token → 一次导入返回两台。
- `TestDiscoveryAllIgnoresHeader`：`access.machine_visibility: all` + 非法头 → 200 且返回全部。
- `TestDiscoveryScopedInvalidHeaderReturns400`：非法头 → 400。
- 上述 scoped 用例都用 `startRelay` 的 scoped 覆盖启动，并通过新的
  `getDiscoveryWithHashes(t, r, token, hashes)` 显式发送请求头（内部复用
  `httpReq`）；既有测试继续跑在 `all` 模式下，不改 `getDiscovery`。

Run: `go test ./relay -run 'TestDiscovery' -count=1`
Expected: 新用例 FAIL。

- [ ] **Step 4: 实现 `VisibleMachines` 与发现过滤**

`VisibleMachines` 在注册表锁内按 `m.tokenHash ∈ allowed` 选取条目，再调用
`m.snapshot()`；`allowed` 为空时返回空切片。`handleDiscoveryMachines`：
`all` 模式走 `Snapshot()`；否则先解析头，失败 `writeJSON(400, ...)`，再用
`VisibleMachines`。不得把 `tokenHash` 放进 `MachineInfo` 或响应。

- [ ] **Step 5: 运行测试**

Run: `go test ./relay -run 'TestDiscovery|TestParseMachineTokenHashes|TestValidateMachineTokenHashes' -count=1`
Expected: PASS。

- [ ] **Step 6: 提交**

```bash
git add relay/machinescope.go relay/registry.go relay/discovery.go relay/discovery_test.go relay/machinescope_test.go
git commit -m "feat(relay): 按导入的 token 哈希过滤机器发现"
```

---

### Task 4: relay 注册字段、client 白名单与 OPEN 授权

**Files:**
- Modify: `internal/proto/control.go`（`RegisterEvent`）
- Modify: `relay/registry.go`（`clientEntry.machineTokens`）
- Modify: `relay/server.go`（`awaitRegister`、错误定义）
- Modify: `relay/bridge.go`（OPEN 校验）
- Test: `internal/proto/control_test.go`
- Test: `relay/bridge_test.go`
- Modify: `protocol.md`（§5、§6.1、§9 说明）

**Interfaces:**
- Consumes: Task 3 的解析器与可见性配置。
- Produces:
  - `RegisterEvent.MachineTokenHashes []string \`json:"machineTokenHashes,omitempty"\``
  - `clientEntry.machineTokens map[string]struct{}`
  - `errInvalidMachineTokenHashes` 的错误事件码 `INVALID_MACHINE_TOKEN_HASHES`
  - 未授权 OPEN 复用 `errUnknownMachine` + `proto.CloseUnknownMachine`

- [ ] **Step 1: 写协议编码测试**

`internal/proto/control_test.go`：带 `MachineTokenHashes` 的 RegisterEvent 编码包含
`machineTokenHashes`；零值不出现该键；解码兼容缺失字段。

Run: `go test ./internal/proto -run TestRegisterEventMachineTokenHashes -count=1`
Expected: FAIL。

- [ ] **Step 2: 添加字段并实现注册校验**

`awaitRegister` 的 client 分支在创建 `clientEntry` 前：
- `all` 模式：不解析，`machineTokens` 留 nil。
- `scoped` 模式：调用 `validateMachineTokenHashes(ev.MachineTokenHashes)`；失败时
  `sendEvent(ErrorEvent{Code:"INVALID_MACHINE_TOKEN_HASHES"})`、`sess.Close()`、返回错误。
- 成功把 map 写入 entry，之后才 `AddClient` / 发 `registered`。

- [ ] **Step 3: 写桥接授权失败测试**

`relay/bridge_test.go`：
- `TestBridgeRejectsUnimportedMachineAsUnknown`：client 不带哈希，OPEN 已注册机器 →
  读到的 CLOSE 原因码为 `0x0001`，且不是 `0x0002`。
- `TestBridgeAllowsImportedMachine`：client 注册带 `hashToken(testMachineToken)` → OPEN 成功。
- `TestBridgeSharedTokenShowsAndAllowsAll`：两台 agent 同 token、一台不同 token；
  client 只导入共享 token → 发现两台共享机器，OPEN 共享机器成功、OPEN 另一台得到 `0x0001`。
- `TestRegisterRejectsInvalidMachineTokenHashes`：`machineTokenHashes:["bad"]` → 收到
  `error` 事件 `INVALID_MACHINE_TOKEN_HASHES` 后会话关闭。
- `TestRegisterAllModeIgnoresMalformedHashes`：`all` 模式下同一坏列表可注册并 OPEN。

Run: `go test ./relay -run 'TestBridgeRejectsUnimported|TestBridgeAllowsImported|TestBridgeSharedToken|TestRegisterRejectsInvalid|TestRegisterAllMode' -count=1`
Expected: FAIL。

- [ ] **Step 4: 实现 OPEN 授权**

`clientConnHandler` 在 `m := s.reg.Machine(op.Target)` 命中后、`m.channels.Add(1)` 前：

```go
if s.cfg.Access.MachineVisibility != machineVisibilityAll {
    if _, ok := cs.entry.machineTokens[m.tokenHash]; !ok {
        ch.CloseReason(proto.CloseUnknownMachine)
        return errUnknownMachine
    }
}
```

每连接通道计数保持在其前面不变。

- [ ] **Step 5: 更新 `protocol.md`**

- §5 client register 字段表增加 `machineTokenHashes`（可选、64 位小写 hex、≤256、
  缺失=空集、非法断开、agent 忽略）。
- §6.1 说明未授权 OPEN 与离线同码 `0x0001`。
- §9 原因码表保持不变，补一句“越权由 relay 以 UNKNOWN_MACHINE 隐藏”。

- [ ] **Step 6: 运行 relay/proto 测试**

Run: `go test ./internal/proto ./relay -count=1`
Expected: PASS。Task 3 已让 `testConfig()` 默认 `all`，既有测试无需逐个改；
新增的 scoped 用例必须显式覆盖。不得把生产默认改成 `all`。

- [ ] **Step 7: 提交**

```bash
git add internal/proto/control.go internal/proto/control_test.go relay/registry.go relay/server.go relay/bridge.go relay/bridge_test.go protocol.md
git commit -m "feat(relay): 按被控端 token 白名单授权 OPEN"
```

---

### Task 5: Swift 传输层与发现请求携带哈希

**Files:**
- Modify: `AdaCore/Sources/AdaProtocol/ControlEvents.swift`
- Modify: `AdaCore/Sources/AdaTransport/Handshake.swift`
- Modify: `AdaCore/Sources/AdaClient/Client.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/RelayConnection.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/MachineDiscovery.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/RelayMonitorService.swift`
- Test: `AdaCore/Tests/AdaTransportTests/HandshakeTests.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/MachineDiscoveryTests.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/RelayMonitorServiceTests.swift`

**Interfaces:**
- Consumes: Task 1 的 `MachineTokenScope` 常量/工具。
- Produces:
  - `RegisterEvent.machineTokenHashes: [String]?`
  - `Handshake.connectAndRegister(..., machineTokenHashes: [String]? = nil, ...)`
  - `Client.connect(..., machineTokenHashes: [String]? = nil, ...)`
  - `RelayConnection.init(..., machineTokenHashes: [String] = [], ...)`
  - `RelayMachineDiscovery.init(..., machineTokenHashes: [String] = [], ...)`
  - `RelayMonitorService.Configuration.machineTokenHashes: [String]`

- [ ] **Step 1: 写 Swift 传输失败测试**

- `HandshakeTests.testRegisterCarriesMachineTokenHashes`：用假 relay 记录注册事件，
  断言 `machineTokenHashes == ["a"*64]`；未传时事件中无该键。
- `MachineDiscoveryTests.testDiscoverySendsMachineTokenHashesHeader`：注入 fetch，
  断言 `X-Ada-Machine-Token-Hashes` 为逗号连接值；空列表时不带该头。
- `RelayMonitorServiceTests`：Configuration 构造带哈希时，真实 `RelayConnection`
  注册事件包含哈希（通过注入 dialer 捕获或假 relay 验证）。

Run: `cd AdaCore && swift test --filter HandshakeTests` 以及
`xcodebuild test -project ADA-controller/AdaController.xcodeproj -scheme AdaControllerApp -destination 'platform=macOS'`
（或项目现有测试命令）对应过滤。
Expected: FAIL（参数/字段不存在）。

- [ ] **Step 2: 实现字段与参数透传**

`RegisterEvent` 增加可选数组；`Handshake` 仅在 `role == "client"` 时设置；
`Client.connect` 透传；`RelayConnection` 保存并传给 `Client.connect`；
`MachineDiscovery` 保存并在非空时设置 `MachineTokenScope.headerName` 请求头；
`RelayMonitorService.Configuration` 增加字段并在构造 `RelayConnection` 时传入。

- [ ] **Step 3: 运行测试**

Run: `cd AdaCore && swift test`；再跑 ADA-controller Core 测试。
Expected: PASS；修复所有调用点编译错误（测试与生产）。

- [ ] **Step 4: 提交**

```bash
git add AdaCore/Sources/AdaProtocol/ControlEvents.swift AdaCore/Sources/AdaTransport/Handshake.swift AdaCore/Sources/AdaClient/Client.swift AdaCore/Tests/AdaTransportTests/HandshakeTests.swift ADA-controller/Sources/AdaControllerCore/Services/RelayConnection.swift ADA-controller/Sources/AdaControllerCore/Services/MachineDiscovery.swift ADA-controller/Sources/AdaControllerCore/Services/RelayMonitorService.swift ADA-controller/Tests/AdaControllerCoreTests/MachineDiscoveryTests.swift ADA-controller/Tests/AdaControllerCoreTests/RelayMonitorServiceTests.swift
git commit -m "feat(swift): 在注册与发现请求中携带被控端 token 哈希"
```

---

### Task 6: helper 配置与 ada-mcp 注册携带哈希

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerCore/MCP/MCPHelperConfig.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/MCPConfigBuilder.swift`
- Modify: `ADA-controller/Sources/ada-mcp/AdaMCPMain.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/MCPHelperConfigTests.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/MCPConfigBuilderTests.swift`

**Interfaces:**
- Consumes: Task 5 的 `RelayConnection` 参数。
- Produces:
  - `MCPHelperConfig.machineTokenHashes: [String]`（缺省 `[]`）
  - `MCPConfigBuilder.helperConfig(..., machineTokenHashes: [String] = [], ...)`
  - `MCPConfigBuilder.writeHelperConfig(..., machineTokenHashes: [String] = [], ...)`

- [ ] **Step 1: 写失败测试**

- 旧 JSON（无 `machineTokenHashes`）解码为 `[]`。
- 带字段的 JSON 往返一致。
- `helperConfig` 输出 JSON 包含 `machineTokenHashes`；默认调用输出空数组。

Run: `xcodebuild test -project ADA-controller/AdaController.xcodeproj -scheme AdaControllerApp -destination 'platform=macOS' -only-testing:AdaControllerCoreTests/MCPHelperConfigTests -only-testing:AdaControllerCoreTests/MCPConfigBuilderTests`
Expected: FAIL。

- [ ] **Step 2: 实现字段与 builder 参数**

`MCPHelperConfig` 增加 `CodingKeys.machineTokenHashes`、init 参数默认 `[]`、
`decodeIfPresent(...) ?? []`。`helperConfig`/`writeHelperConfig` 增加参数并传入 payload。
`AdaMCPMain.run` 构造 `RelayConnection` 时传 `machineTokenHashes: config.machineTokenHashes`。

- [ ] **Step 3: 运行测试**

Run: 同上。
Expected: PASS。

- [ ] **Step 4: 提交**

```bash
git add ADA-controller/Sources/AdaControllerCore/MCP/MCPHelperConfig.swift ADA-controller/Sources/AdaControllerCore/Services/MCPConfigBuilder.swift ADA-controller/Sources/ada-mcp/AdaMCPMain.swift ADA-controller/Tests/AdaControllerCoreTests/MCPHelperConfigTests.swift ADA-controller/Tests/AdaControllerCoreTests/MCPConfigBuilderTests.swift
git commit -m "feat(helper): 在 helper 配置与注册中携带被控端 token 哈希"
```

---

### Task 7: 控制端 token 存储（Keychain JSON）

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/MachineTokenStore.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/SecretStore.swift`（新增账户常量）
- Test: `ADA-controller/Tests/AdaControllerCoreTests/MachineTokenStoreTests.swift`

**Interfaces:**
- Consumes: Task 1 的 `MachineTokenScope`、既有 `SecretStoring`。
- Produces:
  - `public struct ImportedMachineToken: Codable, Equatable, Sendable { public let id: UUID; public var label: String; public var token: String }`
  - `public enum MachineTokenStoreError: Error, Equatable, LocalizedError`
  - `SecretAccounts.machineTokens = "machine-tokens"`
  - `MachineTokenStore.load(from:) throws -> [ImportedMachineToken]`
  - `save(_:to:) throws`
  - `importToken(_ raw: String, label: String, into: [ImportedMachineToken]) throws -> [ImportedMachineToken]`
  - `remove(id: UUID, from: [ImportedMachineToken]) -> [ImportedMachineToken]`
  - `hashes(_:) -> [String]`

- [ ] **Step 1: 写失败测试**

使用 `InMemorySecretStore`：
- 缺失账户 → `[]`；保存后加载往返一致。
- 导入 trim、默认标签、UUID 唯一。
- 非 `A-`/过短 → `invalidToken`；按哈希重复 → `duplicate`；第 257 个 → `limit`。
- Keychain JSON 损坏 → `corrupt`；数组超过 256 → `limit`；元素 token 非法 → `corrupt`。
- 所有错误 `localizedDescription` 不含输入 token。

Run: xcodebuild 仅跑 `MachineTokenStoreTests`。
Expected: FAIL。

- [ ] **Step 2: 实现存储**

JSON 编解码数组；`SecretStoring.get` 返回 nil → `[]`。`load` 校验每项
`MachineTokenScope.isValidToken`、数量 ≤256，否则抛错。`save` 编码后写入账户。
`importToken` 校验前缀/长度、按 `MachineTokenScope.hash` 去重、限额，追加
`ImportedMachineToken(id: UUID(), label: trimmedLabel.isEmpty ? "被控端 token" : trimmedLabel, token: trimmed)`。
`hashes` 调 `MachineTokenScope.hashes(tokens.map(\.token))`。

- [ ] **Step 3: 运行测试**

Run: 同上。
Expected: PASS。

- [ ] **Step 4: 提交**

```bash
git add ADA-controller/Sources/AdaControllerCore/Services/MachineTokenStore.swift ADA-controller/Sources/AdaControllerCore/Services/SecretStore.swift ADA-controller/Tests/AdaControllerCoreTests/MachineTokenStoreTests.swift
git commit -m "feat(controller): 增加被控端 token 的 Keychain 存储"
```

---

### Task 8: 控制端 AppState 与设置页导入/移除

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerUI/AppState.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/Settings/MachinesSettingsTab.swift`
- Test: `ADA-controller/Tests/AdaControllerUIUnitTests/AppStateDiscoveryTests.swift`

**Interfaces:**
- Consumes: Task 7 的 `MachineTokenStore`；Task 5 的 monitor/discovery 参数。
- Produces:
  - `public struct ImportedMachineTokenSummary: Identifiable, Equatable, Sendable { public let id: UUID; public let label: String }`
  - `AppState.machineTokens: [ImportedMachineTokenSummary]`（`@Published private(set)`）
  - `AppState.machineTokenError: String?`
  - `public func importMachineToken(_ raw: String, label: String) -> String?`（nil=成功）
  - `public func removeMachineToken(id: UUID) -> String?`

- [ ] **Step 1: 写 AppState 失败测试**

在 `AppStateDiscoveryTests` 中：
- 启动后导入合法 `A-` token → `machineTokens` 出现摘要、InMemory Keychain 中有 JSON、
  不包含明文 token 的公开属性。
- 重复导入 → 返回错误且列表不变。
- 移除 → 列表为空、Keychain 数组为空。
- 预置损坏 JSON 后 `start()` → `machineTokenError` 非空，且不会发起监控连接
  （可通过注入的 monitor 工厂或状态断言；若现有结构无法注入，至少断言错误可见且
  `snapshot == nil`）。

Run: xcodebuild 仅跑 `AppStateDiscoveryTests`。
Expected: FAIL。

- [ ] **Step 2: 实现 AppState**

- 新增私有 `machineTokenRecords: [ImportedMachineToken]`、公开摘要与错误。
- `start()` 在 client token 加载后调用 `MachineTokenStore.load`；失败设置
  `machineTokenError`、跳过 `startMonitor`，成功则发布摘要。
- `startMonitor` 计算 `machineTokenHashes`，传入 `Configuration` 与
  `RelayMachineDiscovery`。
- import/remove：调用 store、写 Keychain、更新记录/摘要、清除错误、重启监控；
  失败返回可操作消息但不回显值。
- 导入/移除日志只记录数量。

- [ ] **Step 3: 实现设置页**

在 `MachinesSettingsTab` 增加 `machineTokensGroup`：`SecureField("A-...")` +
`TextField("标签（可选）")` + 导入按钮；列表用 `ForEach(appState.machineTokens)` 显示
标签和移除按钮；显示 `machineTokenError`；底部提示“新建会话生效，运行中的会话需重启”。
不把 token 放进 `SettingsDraft`，导入直接调用 AppState。

- [ ] **Step 4: 运行测试与构建**

Run: xcodebuild 跑 `AppStateDiscoveryTests` + 构建 App。
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add ADA-controller/Sources/AdaControllerUI/AppState.swift ADA-controller/Sources/AdaControllerUI/Settings/MachinesSettingsTab.swift ADA-controller/Tests/AdaControllerUIUnitTests/AppStateDiscoveryTests.swift
git commit -m "feat(controller): 设置页导入被控端 token 并重建监控"
```

---

### Task 9: 会话 helper 与配置迁移

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerUI/ChatController.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/ConfigImporter.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/AppState.swift`（`apply(imported:)`）
- Test: `ADA-controller/Tests/AdaControllerCoreTests/ConfigImporterTests.swift`
- Test: `ADA-controller/Tests/AdaControllerUIUnitTests/AppStateDiscoveryTests.swift`

**Interfaces:**
- Consumes: Task 6 的 helper 参数；Task 7 的 `MachineTokenStore`。
- Produces:
  - `ImportedConfig.machineTokens: [String]`
  - ChatController 在写 helper 配置前读取 Keychain 并传哈希
  - AppState.apply 迁移 `machineTokens`

- [ ] **Step 1: 写导入器失败测试**

- AdaLocal JSON 含 `machineTokens` → `ImportedConfig.machineTokens` 等于该数组。
- 缺失字段 → 空数组。
- 非法项被过滤；错误消息不含 token 值。

Run: xcodebuild 仅跑 `ConfigImporterTests`。
Expected: FAIL。

- [ ] **Step 2: 实现导入器与 AppState 迁移**

`ImportedConfig` 增加字段；`fromAdaLocalConfig` 解析 `machineTokens`，只保留字符串并
trim。`AppState.apply`：在保存配置后、写 client token 后，对每个有效项调用
`MachineTokenStore.importToken`（去重/限额），成功后写 Keychain 并重启监控；
失败时回滚配置与已写入的 token 列表到导入前状态，返回可操作错误。日志只报迁移数量。

- [ ] **Step 3: 实现 ChatController**

在 `begin` 写 helper 配置前调用 `MachineTokenStore.load(from: secretStore)`；失败则
`fail("读取被控端 token 失败：...")` 并终止，不启动进程。成功把
`MachineTokenStore.hashes(records)` 传给 `MCPConfigBuilder.writeHelperConfig`。

- [ ] **Step 4: 运行测试**

Run: xcodebuild 跑 `ConfigImporterTests`、`AppStateDiscoveryTests` 与 App 构建。
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add ADA-controller/Sources/AdaControllerUI/ChatController.swift ADA-controller/Sources/AdaControllerCore/Services/ConfigImporter.swift ADA-controller/Sources/AdaControllerUI/AppState.swift ADA-controller/Tests/AdaControllerCoreTests/ConfigImporterTests.swift ADA-controller/Tests/AdaControllerUIUnitTests/AppStateDiscoveryTests.swift
git commit -m "feat(controller): helper 会话使用导入 token 并迁移 AdaLocal 配置"
```

---

### Task 10: AdaLocal 配置、注册与 CLI

**Files:**
- Modify: `local/Sources/AdaLocalCore/Config.swift`
- Modify: `local/Sources/AdaLocalCore/LocalDaemon.swift`
- Modify: `local/Sources/AdaLocalCore/RelayConnection.swift`
- Modify: `local/Sources/AdaLocalCore/CLI.swift`
- Test: `local/Tests/AdaLocalCoreTests/ConfigTests.swift`
- Test: `local/Tests/AdaLocalCoreTests/ShimTests.swift`
- Test: `local/Tests/AdaLocalCoreTests/RelayConnectionTests.swift`

**Interfaces:**
- Consumes: Task 1 的 `MachineTokenScope`；Task 5 的 `Client.connect` 参数。
- Produces:
  - `LocalFileConfig.machineTokens: [String]`（缺省 `[]`，旧 JSON 可加载）
  - `RelayConnection.init(..., machineTokenHashes: [String] = [], ...)`
  - `CLICommand.tokenList / tokenAdd(String) / tokenRemove(Int)`，语法：
    `AdaLocal tokens list | tokens add <A-...> | tokens remove <index>`
  - token 命令直接读写 `LocalPaths.configURL`，不经过 daemon；成功后提示重启 daemon

- [ ] **Step 1: 写配置失败测试**

- 旧 JSON（无 `machineTokens`）加载成功且为 `[]`。
- 非法 token、重复（按哈希）、257 项 → `LocalConfigError.invalid`。
- 合法 token 保存后往返一致，权限仍为 0600。

Run: xcodebuild 跑 AdaLocal `ConfigTests`。
Expected: FAIL。

- [ ] **Step 2: 实现配置与 daemon**

给 `LocalFileConfig` 增加字段并手写 `init(from:)`（`decodeIfPresent`），保留
`encode` 合成。`validate` 校验每项 `MachineTokenScope.isValidToken`、按
`MachineTokenScope.hash` 去重、≤256。`local/.../RelayConnection.swift` 增加
`machineTokenHashes: [String] = []` 参数并传给 `Client.connect`；`LocalDaemon.init`
构造 `RelayConnection` 时传 `machineTokenHashes: MachineTokenScope.hashes(config.machineTokens)`。

- [ ] **Step 3: 写 CLI 失败测试**

`ShimTests`：`CLI.parse(["tokens","list"])`、`["tokens","add","A-..."]`、
`["tokens","remove","1"]`；缺参数/非法索引抛 `CLIError.usage`。
另加 `LocalTokenCLITests`（可放同一文件）用临时 `configURL` 验证 add/list/remove
往返、重复 token 拒绝、保存后文件权限仍为 0600。
`RelayConnectionTests`：构造带 `machineTokenHashes` 的连接，用注入的 dialer/假 relay
断言注册事件包含该数组。

Run: xcodebuild 跑 `ShimTests`、`LocalTokenCLITests`、`RelayConnectionTests`。
Expected: FAIL。

- [ ] **Step 4: 实现 CLI token 命令**

在 `CLI.parse` 增加分支；`CLI.run` 对 token 命令调用新增的内部函数
`LocalTokenCLI.run(command:configURL:)`（可注入临时 URL 供测试）：加载配置、校验、
修改 `machineTokens`、保存（0600）、打印结果。`list` 只输出序号与固定文案，不输出
token 或哈希。其余命令保持原 daemon 路径。

- [ ] **Step 5: 运行测试**

Run: xcodebuild 跑 AdaLocal 全部测试。
Expected: PASS。

- [ ] **Step 6: 提交**

```bash
git add local/Sources/AdaLocalCore/Config.swift local/Sources/AdaLocalCore/LocalDaemon.swift local/Sources/AdaLocalCore/RelayConnection.swift local/Sources/AdaLocalCore/CLI.swift local/Tests/AdaLocalCoreTests/ConfigTests.swift local/Tests/AdaLocalCoreTests/ShimTests.swift local/Tests/AdaLocalCoreTests/RelayConnectionTests.swift
git commit -m "feat(local): 支持被控端 token 导入并在连接中携带哈希"
```

---

### Task 11: 文档、全量回归与手工验收

**Files:**
- Modify: `README.md`（升级顺序、导入步骤、`access.machine_visibility`、共用 token）
- Modify: `protocol.md`（若 Task 4 有遗漏）
- Modify: `relay.example.yaml`（若 Task 2 有遗漏）

**Interfaces:**
- Consumes: 前 10 个任务。
- Produces: 可发布的完整功能与验证记录。

- [ ] **Step 1: 更新 README**

补充：
- 默认 `scoped` 是破坏性升级：先升级客户端，再切 relay；`all` 仅灰度。
- 控制端设置 → 机器 → 被控端 token：导入、移除、新会话生效。
- 共用 token：动态 `A-` token 可多机共用；静态 token 仍绑定单一分组名。
- AdaLocal：`tokens add/remove/list` 与重启提示。
- `max_connections_per_token` 需按共用机器数调整。

- [ ] **Step 2: 全量 Go 验证**

```bash
go test ./...
go test -race ./...
go vet ./...
GOOS=windows GOARCH=amd64 go build ./...
GOOS=linux GOARCH=amd64 go build ./...
```
Expected: 全部通过。

- [ ] **Step 3: 全量 Swift 验证**

```bash
cd AdaCore && swift test
xcodebuild test -project ADA-controller/AdaController.xcodeproj -scheme AdaControllerApp -destination 'platform=macOS'
xcodebuild test -project local/AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS'
xcodebuild test -project agent/mac/AgentMac.xcodeproj -scheme AgentMacApp -destination 'platform=macOS'
```
Expected: 全部 `TEST SUCCEEDED`。

- [ ] **Step 4: 手工验收（本机 relay + 两个假 agent）**

1. `access.machine_visibility: scoped` 启动 relay；两台 agent 分别用 `T1`、`T2`。
2. 控制端不导入 → 发现列表为空。
3. 导入 `T1` → 只出现 `T1` 的机器；对 `T2` 的 key 直接 OPEN 得到 `0x0001`。
4. 再导入 `T2` → 两台都出现且可控。
5. 移除 `T1` → 新监控连接只剩 `T2`；旧聊天会话重启后同样只剩 `T2`。
6. 切 `all` 重启 relay → 未导入也能看到全部（回滚验证）。

- [ ] **Step 5: 提交**

```bash
git add README.md protocol.md relay.example.yaml
git commit -m "docs: 说明被控端 token 导入与 scoped 升级流程"
```

---

## Self-Review

- **Spec coverage:** §4.1→Task 2；§4.2→Task 3/4/5；§4.3→Task 3/4；§4.4→Task 7/8/9；
  §4.5→Task 10；§4.6→Task 3/7/10；§4.7→Task 0/11；§4.8→Task 3/4/7；§4.9→各任务测试 +
  Task 11。
- **Type consistency:** `machineTokenHashes` 在 Go/Swift 注册事件、helper 配置、
  `RelayConnection`、`MachineDiscovery` 中同名；`MachineTokenScope.hashes` 是唯一
  Swift 哈希入口；relay 只有 `parseMachineTokenHashes`（请求头）与
  `validateMachineTokenHashes`（注册数组）两个入口。
- **Proportion:** 任务按子系统拆分；每个任务先测试后实现并独立提交。
- **Open items:** 设置页具体布局、Keychain JSON 版本字段、AdaLocal UI 入口留给实现者。
