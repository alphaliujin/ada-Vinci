# 客户端识别编号 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 客户端在 relay 的展示标识由随机串改为 `client-<公网IP>-<主机名>[-<私网IP>]`，重连后保持稳定，并同步体现在仪表盘、relay 日志与 agent attach/detach 事件中。

**Architecture:** relay 从连接源地址取公网 IP、从 register 的 `hostname` 取主机名、从新增可选字段 `privateIP` 取客户端自报的私网 IP，合成基础标识；注册表在锁内为重复标识分配 `-2/-3…` 后缀。Swift 侧给 `RegisterEvent` / `Handshake` / `Client` 增加可选 `privateIP` 贯通；AdaLocal 用 `getifaddrs` 检测首选私网 IPv4 并在连接时上报。

**Tech Stack:** Go（relay、internal/proto）、Swift 5 / macOS 14（AdaCore、AdaLocalCore）、XcodeGen + xcodebuild。

**Spec:** `docs/superpowers/specs/2026-12-06-client-identity-design.md`

## Global Constraints

- `protocol.md` v1 冻结：只新增可选字段 `privateIP`，不升 `protoVersion`，不加帧/事件/通道类型。
- 标识格式固定：`client-<公网IP>-<主机名>[-<私网IP>]`；公网 IP 取 `r.RemoteAddr`，不做 `X-Forwarded-For`。
- 回退固定：公网 IP 无法解析 → `unknown-ip`；主机名空/全空白 → `unknown-host`；私网 IP 空或非法 → 省略该段。
- 去重后缀 `-2`、`-3`…；不做同标识顶替踢线。
- `privateIP` 仅用于展示，不参与鉴权与路由；token 不得出现在日志/UI。
- Go 门槛：`go test -race ./...`、`go vet ./...`、`gofmt -l .`。
- Swift 门槛：`cd AdaCore && swift test`；local：`cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local test`。
- 互操作：`scripts/interop.sh`（Swift test + `go test -tags interop ./relay -run TestSwiftInterop -v`）。
- 提交信息用中文，沿用仓库 `feat:` / `docs:` 风格。

## Review Focus

- 旧版客户端（v0.1.0，不带 `privateIP`）注册：标识退化为 `client-<公网IP>-<主机名>`，注册成功且无空尾段。
- 同一 NAT 下同主机名且同私网 IP 的多条连接：ID 依次 `-2`/`-3`，attach/detach 与通道计数不串号。
- IPv6 公网源地址：标识用 `[...]` 包裹，`net.SplitHostPort` 正确解析、不产生畸形 ID。
- 主机名含中文/空白/控制字符/超长：清洗与按 rune 截断后仍是合法展示串，不截断半个字符。
- 客户端完全没有可用私网 IPv4（只有回环）：检测返回 nil，注册继续、标识省略私网段。

---

## 文件结构

```
relay/
  identity.go            # 新建：buildClientID / 主机名清洗 / IP 格式化
  identity_test.go       # 新建：标识合成与截断测试
  registry.go            # 修改：AddClient 锁内分配唯一后缀
  registry_test.go       # 修改：唯一后缀与并发测试
  server.go              # 修改：client 注册分支改用 buildClientID
  server_test.go         # 修改：客户端 ID 精确断言 + 注册身份集成测试
  admin_test.go          # 修改：去掉随机 ID 长度断言
internal/proto/
  control.go             # 修改：RegisterEvent.PrivateIP
  control_test.go        # 修改：JSON 契约
protocol.md              # 修改：§5 privateIP 说明、§8 标识格式示例
AdaCore/Sources/
  AdaProtocol/ControlEvents.swift   # 修改：privateIP 字段
  AdaTransport/Handshake.swift      # 修改：connectAndRegister 透传
  AdaClient/Client.swift            # 修改：connect 透传
AdaCore/Tests/
  AdaProtocolTests/ControlEventsTests.swift
  AdaTransportTests/HandshakeTests.swift
  AdaClientTests/ClientTests.swift
local/Sources/AdaLocalCore/
  LocalNetwork.swift     # 新建：getifaddrs 私网 IPv4 检测（可注入纯函数）
  RelayConnection.swift  # 修改：privateIPProvider + 连接时上报
local/Tests/AdaLocalCoreTests/
  LocalNetworkTests.swift
  RelayConnectionTests.swift
```

---

## Task 1: relay 客户端标识合成（Go + 协议文档）

**Files:**
- Modify: `internal/proto/control.go:14-23`
- Modify: `internal/proto/control_test.go:8-20`
- Create: `relay/identity.go`
- Create: `relay/identity_test.go`
- Modify: `relay/registry.go:214-218`
- Modify: `relay/registry_test.go`
- Modify: `relay/server.go:310-312`
- Modify: `relay/server_test.go:34-41`
- Modify: `relay/admin_test.go:168-174`
- Modify: `protocol.md`（§5 注册握手、§8 在场事件）

**Interfaces:**
- Consumes: `proto.RegisterEvent`、`clientEntry`、`Registry`（现有）。
- Produces:
  - `proto.RegisterEvent.PrivateIP string`，JSON 标签 `privateIP,omitempty`
  - `func buildClientID(remoteAddr, hostname, privateIP string) string`
  - `func (r *Registry) AddClient(c *clientEntry) string`（返回最终 ID，并写回 `c.id`）

- [ ] **Step 1: 写失败的 proto JSON 契约测试**

在 `internal/proto/control_test.go` 的 `TestRegisterEventJSON` 中给事件设置 `PrivateIP = "192.168.1.23"`，并把 `want` 改为包含结尾 `,"privateIP":"192.168.1.23"`。另加：

```go
func TestRegisterEventOmitsEmptyPrivateIP(t *testing.T) {
    r := NewRegisterEvent("client", "")
    b, err := json.Marshal(r)
    if err != nil {
        t.Fatal(err)
    }
    var m map[string]any
    if err := json.Unmarshal(b, &m); err != nil {
        t.Fatal(err)
    }
    if _, ok := m["privateIP"]; ok {
        t.Fatalf("空 privateIP 不应出现在 JSON: %s", b)
    }
}
```

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./internal/proto -run 'TestRegisterEvent' -v`
Expected: FAIL，编译错误 `ev.PrivateIP undefined`（或字段不存在）。

- [ ] **Step 3: 实现字段**

在 `internal/proto/control.go` 的 `RegisterEvent` 末尾追加：

```go
PrivateIP string `json:"privateIP,omitempty"` // 仅 client：本机私网 IPv4，relay 展示标识用
```

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./internal/proto -run 'TestRegisterEvent' -v`
Expected: PASS。

- [ ] **Step 5: 写失败的标识合成测试**

创建 `relay/identity_test.go`：

```go
package main

import (
    "strings"
    "testing"
)

func TestBuildClientID(t *testing.T) {
    tests := []struct {
        name, remote, hostname, privateIP, want string
    }{
        {"IPv4 全字段", "203.0.113.5:51234", "alpha-macbook.local", "192.168.1.23", "client-203.0.113.5-alpha-macbook.local-192.168.1.23"},
        {"IPv6 公网", "[2001:db8::1]:51234", "mac", "", "client-[2001:db8::1]-mac"},
        {"空主机名", "203.0.113.5:1", "", "", "client-203.0.113.5-unknown-host"},
        {"非法私网 IP", "203.0.113.5:1", "mac", "not-an-ip", "client-203.0.113.5-mac"},
        {"源地址无端口", "203.0.113.5", "mac", "", "client-203.0.113.5-mac"},
        {"空源地址", "", "mac", "", "client-unknown-ip-mac"},
        {"空白与控制字符", "10.0.0.1:1", "my host\tname", "", "client-10.0.0.1-my-host-name"},
        {"私网 IPv6", "203.0.113.5:1", "mac", "fd00::5", "client-203.0.113.5-mac-[fd00::5]"},
    }
    for _, tt := range tests {
        t.Run(tt.name, func(t *testing.T) {
            if got := buildClientID(tt.remote, tt.hostname, tt.privateIP); got != tt.want {
                t.Fatalf("buildClientID = %q, want %q", got, tt.want)
            }
        })
    }
}

func TestBuildClientIDTruncatesHostnameByRune(t *testing.T) {
    got := buildClientID("10.0.0.1:1", strings.Repeat("机", 120), "")
    want := "client-10.0.0.1-" + strings.Repeat("机", 100)
    if got != want {
        t.Fatalf("buildClientID = %q, want %q", got, want)
    }
}
```

- [ ] **Step 6: 运行测试确认失败**

Run: `go test ./relay -run 'TestBuildClientID' -v`
Expected: FAIL，编译错误 `undefined: buildClientID`。

- [ ] **Step 7: 实现标识合成**

创建 `relay/identity.go`，包含：

```go
// buildClientID 合成客户端展示标识：client-<公网IP>-<主机名>[-<私网IP>]。
// 公网 IP 取自连接源地址（不可解析时用原值）；主机名清洗后为空回退 unknown-host；
// 私网 IP 仅在 net.ParseIP 校验通过时追加。IPv6 段用 [...] 包裹。
func buildClientID(remoteAddr, hostname, privateIP string) string

// sanitizeHostname：去首尾空白；空白与控制字符替换为 '-'；按 rune 截断到 100 字符；
// 结果为空返回 "unknown-host"。
func sanitizeHostname(s string) string

// publicHost：net.SplitHostPort 取 host；失败时用去空白的原值；空值返回 "unknown-ip"。
func publicHost(remoteAddr string) string

// formatIDIP：含 ':' 的地址用 "[addr]" 包裹。
func formatIDIP(host string) string
```

- [ ] **Step 8: 运行测试确认通过**

Run: `go test ./relay -run 'TestBuildClientID' -v`
Expected: PASS。

- [ ] **Step 9: 写失败的注册表唯一后缀测试**

在 `relay/registry_test.go` 追加（import 需要 `reflect`）：

```go
func TestAddClientAssignsUniqueIDs(t *testing.T) {
    r := NewRegistry()
    base := "client-203.0.113.5-mac-192.168.1.23"
    if got := r.AddClient(newClientEntry(base, nil, "203.0.113.5:1")); got != base {
        t.Fatalf("第一个 ID = %q, want %q", got, base)
    }
    c2 := newClientEntry(base, nil, "203.0.113.5:2")
    if got := r.AddClient(c2); got != base+"-2" {
        t.Fatalf("第二个 ID = %q, want %q", got, base+"-2")
    }
    if c2.id != base+"-2" {
        t.Fatalf("条目 ID 未写回: %q", c2.id)
    }
    r.RemoveClient(base)
    if got := r.AddClient(newClientEntry(base, nil, "203.0.113.5:3")); got != base {
        t.Fatalf("重连应恢复基础 ID，得到 %q", got)
    }
}

func TestAddClientConcurrentIDsAreUnique(t *testing.T) {
    r := NewRegistry()
    base := "client-203.0.113.5-mac"
    const n = 3
    ids := make(chan string, n)
    for i := 0; i < n; i++ {
        go func() { ids <- r.AddClient(newClientEntry(base, nil, "x")) }()
    }
    seen := map[string]bool{}
    for i := 0; i < n; i++ {
        seen[<-ids] = true
    }
    want := map[string]bool{base: true, base + "-2": true, base + "-3": true}
    if !reflect.DeepEqual(seen, want) {
        t.Fatalf("并发 ID = %v, want %v", seen, want)
    }
}
```

- [ ] **Step 10: 运行测试确认失败**

Run: `go test ./relay -run 'TestAddClient' -v`
Expected: FAIL，编译错误（`AddClient` 不返回值，无法用于比较）。

- [ ] **Step 11: 实现唯一后缀分配**

把 `relay/registry.go` 的 `AddClient` 改为（import `strconv`）：

```go
// AddClient 登记客户端连接；基础标识已被占用时依次追加 -2、-3… 后缀。
// 返回最终分配的 ID，并写回 c.id。
func (r *Registry) AddClient(c *clientEntry) string {
    r.mu.Lock()
    defer r.mu.Unlock()
    base := c.id
    id := base
    for n := 2; ; n++ {
        if _, exists := r.clients[id]; !exists {
            break
        }
        id = base + "-" + strconv.Itoa(n)
    }
    c.id = id
    r.clients[id] = c
    return id
}
```

- [ ] **Step 12: 运行测试确认通过**

Run: `go test ./relay -run 'TestAddClient' -v`
Expected: PASS。

- [ ] **Step 13: 写失败的注册集成测试**

在 `relay/server_test.go` 追加：

```go
func TestClientRegisterIdentity(t *testing.T) {
    r := startRelay(t, nil)
    sess := dialRaw(t, r, "/client", testClientToken, proto.RoleInitiator)
    ev := proto.NewRegisterEvent(roleClient, "")
    ev.Hostname = "alpha-macbook.local"
    ev.PrivateIP = "192.168.1.23"
    sendEvent(t, sess, ev)
    if got := waitEvent(t, sess); got["type"] != "registered" {
        t.Fatalf("期望 registered，得到 %v", got)
    }
    _, clients := r.srv.reg.Snapshot()
    want := "client-127.0.0.1-alpha-macbook.local-192.168.1.23"
    if len(clients) != 1 || clients[0].ID != want {
        t.Fatalf("clients = %+v, want ID %q", clients, want)
    }
}
```

- [ ] **Step 14: 运行测试确认失败**

Run: `go test ./relay -run 'TestClientRegisterIdentity' -v`
Expected: FAIL（ID 仍是 `client-<16 位 hex>`）。

- [ ] **Step 15: 接线并更新既有断言**

`relay/server.go` 的 client 分支改为：

```go
entry := newClientEntry(buildClientID(remoteAddr, ev.Hostname, ev.PrivateIP), sess, remoteAddr)
s.reg.AddClient(entry)
```

同时更新既有测试为精确断言（`dialClient` 不发送 hostname/privateIP，源地址为 127.0.0.1）：

- `relay/admin_test.go` 的 `TestAdminMachinesAndClients`：把前缀断言与长度断言替换为
  `cresp.Clients[0].ID != "client-127.0.0.1-unknown-host"`。
- `relay/server_test.go` 的 `TestClientRegister`：同样断言 `clients[0].ID == "client-127.0.0.1-unknown-host"`。

- [ ] **Step 16: 运行 relay 测试确认通过**

Run: `go test ./relay -v`
Expected: PASS（含 `TestClientRegisterIdentity`、`TestAdminMachinesAndClients`、`TestClientRegister`）。

- [ ] **Step 17: 更新协议文档**

`protocol.md`：

- §5 的字段列表补一条：`privateIP`：可选，仅 client；本机私网 IPv4，relay 用于生成客户端展示标识，不参与鉴权与路由。
- §5 补一句：relay 为每条 client 连接生成展示标识 `client-<公网IP>-<主机名>[-<私网IP>]`，并发重名时追加 `-2`、`-3`…。
- §8 两条示例改为新格式，例如：
  `{"type":"attach","client":"client-203.0.113.5-alpha-macbook.local-192.168.1.23","channels":1}`
  `{"type":"detach","client":"client-203.0.113.5-alpha-macbook.local-192.168.1.23"}`

- [ ] **Step 18: 全量 Go 门槛**

Run: `go test -race ./... && go vet ./... && gofmt -l .`
Expected: 测试全绿；`go vet` 无输出；`gofmt -l .` 无输出。

- [ ] **Step 19: 提交**

```bash
git add internal/proto/control.go internal/proto/control_test.go relay/identity.go relay/identity_test.go relay/registry.go relay/registry_test.go relay/server.go relay/server_test.go relay/admin_test.go protocol.md
git commit -m "feat(relay): 客户端标识改为公网IP-主机名-私网IP"
```

---

## Task 2: Swift 注册字段贯通（AdaCore）

**Files:**
- Modify: `AdaCore/Sources/AdaProtocol/ControlEvents.swift:7-21`
- Modify: `AdaCore/Sources/AdaTransport/Handshake.swift:22-27,44-50`
- Modify: `AdaCore/Sources/AdaClient/Client.swift:12-17`
- Test: `AdaCore/Tests/AdaProtocolTests/ControlEventsTests.swift`
- Test: `AdaCore/Tests/AdaTransportTests/HandshakeTests.swift`
- Test: `AdaCore/Tests/AdaClientTests/ClientTests.swift`

**Interfaces:**
- Consumes: 无。
- Produces:
  - `RegisterEvent.privateIP: String?`
  - `Handshake.connectAndRegister(..., privateIP: String? = nil, timeout: Duration = .seconds(10))`
  - `Client.connect(..., privateIP: String? = nil, timeout: Duration = .seconds(10))`

- [ ] **Step 1: 写失败的协议序列化测试**

在 `AdaCore/Tests/AdaProtocolTests/ControlEventsTests.swift` 的 `testClientRegisterOmitsEmptyFields` 中追加
`XCTAssertNil(obj["privateIP"])`，并新增：

```swift
func testClientRegisterCarriesPrivateIP() throws {
    var ev = RegisterEvent(role: "client", machineName: "")
    ev.privateIP = "192.168.1.23"
    let obj = try JSONSerialization.jsonObject(with: encoder.encode(ev)) as! [String: Any]
    XCTAssertEqual(obj["privateIP"] as? String, "192.168.1.23")
}
```

- [ ] **Step 2: 运行测试确认失败**

Run: `cd AdaCore && swift test --filter ControlEventsTests`
Expected: FAIL，编译错误 `value of type 'RegisterEvent' has no member 'privateIP'`。

- [ ] **Step 3: 实现字段**

在 `AdaCore/Sources/AdaProtocol/ControlEvents.swift` 的 `RegisterEvent` 中追加：

```swift
public var privateIP: String?
```

（合成的 `Codable` 对 nil 使用 `encodeIfPresent`，空值自然省略。）

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter ControlEventsTests`
Expected: PASS。

- [ ] **Step 5: 写失败的握手测试**

在 `AdaCore/Tests/AdaTransportTests/HandshakeTests.swift` 的
`testClientRegistrationFillsOnlyHostname` 中追加 `XCTAssertNil(obj["privateIP"])`，并新增：

```swift
func testClientRegistrationCarriesPrivateIP() async throws {
    let (clientTr, relayTr) = await PipeTransport.pair()
    let relay = Session(transport: relayTr, role: .initiator, handler: nil)
    Task {
        switch await relay.nextEvent(timeout: .seconds(2)) {
        case .event(let data):
            let obj = (try! JSONSerialization.jsonObject(with: data)) as! [String: Any]
            XCTAssertEqual(obj["role"] as? String, "client")
            XCTAssertEqual(obj["privateIP"] as? String, "192.168.1.23")
            try! await relay.sendEvent(Data(
                #"{"type":"registered","protoVersion":1,"attached":false}"#.utf8))
        default: XCTFail("未收到 register")
        }
    }
    let (session, _) = try await Handshake.connectAndRegister(
        baseURL: URL(string: "https://relay.test")!, endpoint: "client",
        token: "tok", role: "client", machineName: "", handler: nil,
        dialer: { _, _ in clientTr },
        statusProbe: { _, _ in nil },
        privateIP: "192.168.1.23", timeout: .seconds(2))
    await session.close(); await relay.close()
}
```

- [ ] **Step 6: 运行测试确认失败**

Run: `cd AdaCore && swift test --filter HandshakeTests`
Expected: FAIL，编译错误（`connectAndRegister` 无 `privateIP` 参数）。

- [ ] **Step 7: 实现透传**

`Handshake.connectAndRegister` 签名在 `statusProbe` 与 `timeout` 之间加
`privateIP: String? = nil`，并在构造 `reg` 后赋值：

```swift
reg.privateIP = privateIP
```

- [ ] **Step 8: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter HandshakeTests`
Expected: PASS。

- [ ] **Step 9: 写失败的客户端透传测试**

在 `AdaCore/Tests/AdaClientTests/ClientTests.swift` 中：

1. 给 `FakeRelay.acceptRegistration` 加 `@discardableResult` 并返回 `RegisterEvent?`
   （解码成功返回 `reg`，失败或非事件返回 nil；原有调用不受影响）。
2. 新增：

```swift
func testConnectForwardsPrivateIP() async throws {
    let (clientTr, relayTr) = await PipeTransport.pair()
    let relay = FakeRelay(transport: relayTr)
    let registration = Task { await relay.acceptRegistration() }
    let client = try await Client.connect(
        relayURL: URL(string: "https://relay.test")!, token: "tok",
        dialer: { _, _ in clientTr }, statusProbe: { _, _ in nil },
        privateIP: "192.168.1.23", timeout: .seconds(2))
    let reg = await registration.value
    XCTAssertEqual(reg?.privateIP, "192.168.1.23")
    await client.close(); await relay.close()
}
```

- [ ] **Step 10: 运行测试确认失败**

Run: `cd AdaCore && swift test --filter ClientTests`
Expected: FAIL，编译错误（`Client.connect` 无 `privateIP` 参数）。

- [ ] **Step 11: 实现客户端透传**

`Client.connect` 签名在 `statusProbe` 与 `timeout` 之间加 `privateIP: String? = nil`，
并传给 `Handshake.connectAndRegister(..., privateIP: privateIP, ...)`。

- [ ] **Step 12: 运行 AdaCore 全量测试**

Run: `cd AdaCore && swift test`
Expected: PASS。

- [ ] **Step 13: 提交**

```bash
git add AdaCore/Sources/AdaProtocol/ControlEvents.swift AdaCore/Sources/AdaTransport/Handshake.swift AdaCore/Sources/AdaClient/Client.swift AdaCore/Tests/AdaProtocolTests/ControlEventsTests.swift AdaCore/Tests/AdaTransportTests/HandshakeTests.swift AdaCore/Tests/AdaClientTests/ClientTests.swift
git commit -m "feat(adacore): register 增加可选 privateIP 并透传"
```

---

## Task 3: AdaLocal 私网 IP 检测与上报（local）

**Files:**
- Create: `local/Sources/AdaLocalCore/LocalNetwork.swift`
- Create: `local/Tests/AdaLocalCoreTests/LocalNetworkTests.swift`
- Modify: `local/Sources/AdaLocalCore/RelayConnection.swift:36-76,92-100`
- Modify: `local/Tests/AdaLocalCoreTests/RelayConnectionTests.swift:24-31`
- Regenerate: `local/AdaLocal.xcodeproj`（`xcodegen generate` 后一并提交）

**Interfaces:**
- Consumes: `Client.connect(..., privateIP: String? = nil, ...)`（Task 2）。
- Produces:
  - `LocalInterface { name: String, address: String, isUp: Bool, isLoopback: Bool }`
  - `LocalNetwork.primaryPrivateIPv4() -> String?`
  - `LocalNetwork.primaryPrivateIPv4(from: [LocalInterface]) -> String?`
  - `RelayConnection.init(..., privateIPProvider: @Sendable @escaping () -> String? = { LocalNetwork.primaryPrivateIPv4() }, ...)`

- [ ] **Step 1: 写失败的私网 IP 检测测试**

创建 `local/Tests/AdaLocalCoreTests/LocalNetworkTests.swift`：

```swift
import XCTest
@testable import AdaLocalCore

final class LocalNetworkTests: XCTestCase {
    private func iface(_ name: String, _ address: String,
                       up: Bool = true, loopback: Bool = false) -> LocalInterface {
        LocalInterface(name: name, address: address, isUp: up, isLoopback: loopback)
    }

    func testSkipsLoopbackDownAndLinkLocal() {
        let interfaces = [
            iface("lo0", "127.0.0.1", loopback: true),
            iface("en5", "169.254.10.1"),
            iface("en3", "10.0.0.9", up: false),
            iface("en1", "192.168.1.23"),
        ]
        XCTAssertEqual(LocalNetwork.primaryPrivateIPv4(from: interfaces), "192.168.1.23")
    }

    func testPrefersEn0OverAlphabeticalOrder() {
        let interfaces = [
            iface("awdl0", "10.1.1.1"),
            iface("en0", "192.168.1.23"),
        ]
        XCTAssertEqual(LocalNetwork.primaryPrivateIPv4(from: interfaces), "192.168.1.23")
    }

    func testFallsBackToInterfaceNameOrder() {
        let interfaces = [iface("en2", "10.0.0.2"), iface("en1", "10.0.0.1")]
        XCTAssertEqual(LocalNetwork.primaryPrivateIPv4(from: interfaces), "10.0.0.1")
    }

    func testNoCandidatesReturnsNil() {
        let interfaces = [iface("lo0", "127.0.0.1", loopback: true)]
        XCTAssertNil(LocalNetwork.primaryPrivateIPv4(from: interfaces))
    }
}
```

- [ ] **Step 2: 运行测试确认失败**

Run: `cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local -only-testing:AdaLocalCoreTests/LocalNetworkTests test`
Expected: FAIL，编译错误 `cannot find 'LocalInterface' / 'LocalNetwork' in scope`。

- [ ] **Step 3: 实现检测工具**

创建 `local/Sources/AdaLocalCore/LocalNetwork.swift`：

```swift
import Foundation
import Darwin

public struct LocalInterface: Equatable, Sendable {
    public let name: String
    public let address: String
    public let isUp: Bool
    public let isLoopback: Bool
    public init(name: String, address: String, isUp: Bool, isLoopback: Bool) {
        self.name = name
        self.address = address
        self.isUp = isUp
        self.isLoopback = isLoopback
    }
}

public enum LocalNetwork {
    /// 首选本机私网 IPv4：跳过 loopback、down、link-local；优先 en0，其余按接口名字典序。
    public static func primaryPrivateIPv4() -> String? {
        primaryPrivateIPv4(from: systemIPv4Interfaces())
    }

    /// 纯函数（测试注入用）。
    public static func primaryPrivateIPv4(from interfaces: [LocalInterface]) -> String? {
        interfaces
            .filter { $0.isUp && !$0.isLoopback && !$0.address.hasPrefix("169.254.") }
            .sorted { a, b in
                if (a.name == "en0") != (b.name == "en0") { return a.name == "en0" }
                return a.name < b.name
            }
            .first?.address
    }

    private static func systemIPv4Interfaces() -> [LocalInterface] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
        defer { freeifaddrs(first) }
        var result: [LocalInterface] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { continue }
            let flags = Int32(ifa.ifa_flags)
            result.append(LocalInterface(
                name: String(cString: ifa.ifa_name),
                address: String(cString: host),
                isUp: flags & IFF_UP != 0,
                isLoopback: flags & IFF_LOOPBACK != 0))
        }
        return result
    }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd local && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local -only-testing:AdaLocalCoreTests/LocalNetworkTests test`
Expected: PASS。

- [ ] **Step 5: 写失败的注册上报测试**

`local/Tests/AdaLocalCoreTests/RelayConnectionTests.swift`：

1. `makeConnection` 增加 `privateIPProvider: { "192.168.1.23" }`。
2. 新增：

```swift
func testRegisterCarriesInjectedPrivateIP() async {
    let (clientTr, relayTr) = await PipeTransport.pair()
    let relay = ScriptedRelay(transport: relayTr)
    let conn = makeConnection(clientTr)
    let registered = expectation(description: "registered")
    Task {
        let reg = await relay.nextRegister()
        XCTAssertEqual(reg?.role, "client")
        XCTAssertEqual(reg?.privateIP, "192.168.1.23")
        try? await relay.sendRegistered()
        registered.fulfill()
    }
    let runTask = Task { await conn.run() }
    await fulfillment(of: [registered], timeout: 3)
    await conn.stop()
    runTask.cancel()
    await relay.close()
}

func testRegisterWithoutPrivateIPKeepsNil() async {
    let (clientTr, relayTr) = await PipeTransport.pair()
    let relay = ScriptedRelay(transport: relayTr)
    let conn = RelayConnection(
        relayURL: URL(string: "https://relay.test")!, token: "tok",
        dialer: { _, _ in clientTr }, statusProbe: { _, _ in nil },
        privateIPProvider: { nil },
        registerTimeout: .seconds(2), backoffBase: .milliseconds(20),
        backoffMax: .milliseconds(20), backoffJitter: 0)
    let registered = expectation(description: "registered")
    Task {
        let reg = await relay.nextRegister()
        XCTAssertEqual(reg?.role, "client")
        XCTAssertNil(reg?.privateIP)
        try? await relay.sendRegistered()
        registered.fulfill()
    }
    let runTask = Task { await conn.run() }
    await fulfillment(of: [registered], timeout: 3)
    await conn.stop()
    runTask.cancel()
    await relay.close()
}
```

- [ ] **Step 6: 运行测试确认失败**

Run: `cd local && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local -only-testing:AdaLocalCoreTests/RelayConnectionTests test`
Expected: FAIL，编译错误（`RelayConnection` 无 `privateIPProvider` 参数）。

- [ ] **Step 7: 实现 provider 与上报**

`RelayConnection`：

1. 新增存储属性
   `private let privateIPProvider: @Sendable () -> String?`
2. `init` 在 `statusProbe` 之后加参数
   `privateIPProvider: @Sendable @escaping () -> String? = { LocalNetwork.primaryPrivateIPv4() }`，
   并赋值。
3. `run()` 中把连接调用改为：

```swift
let client = try await Client.connect(
    relayURL: relayURL, token: token,
    dialer: dialer, statusProbe: statusProbe,
    privateIP: privateIPProvider(), timeout: registerTimeout)
```

- [ ] **Step 8: 运行测试确认通过**

Run: `cd local && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local -only-testing:AdaLocalCoreTests test`
Expected: PASS。

- [ ] **Step 9: 提交（含重新生成的 Xcode 工程）**

```bash
cd local && xcodegen generate
cd ..
git add local/Sources/AdaLocalCore/LocalNetwork.swift local/Tests/AdaLocalCoreTests/LocalNetworkTests.swift local/Sources/AdaLocalCore/RelayConnection.swift local/Tests/AdaLocalCoreTests/RelayConnectionTests.swift local/AdaLocal.xcodeproj
git commit -m "feat(adalocal): 注册时上报本机私网 IPv4"
```

---

## Task 4: 全量验证与手工验收

**Files:** 无（只运行验证）。

- [ ] **Step 1: Go 全量**

Run: `go test -race ./... && go vet ./... && gofmt -l .`
Expected: 测试全绿；`go vet` 与 `gofmt -l .` 无输出。

- [ ] **Step 2: Swift 全量**

Run: `cd AdaCore && swift test`
Expected: PASS。

- [ ] **Step 3: AdaLocal 全量**

Run: `cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local test`
Expected: PASS。

- [ ] **Step 4: 互操作回归**

Run: `scripts/interop.sh`
Expected: Swift 测试与 `TestSwiftInterop` 全绿。

- [ ] **Step 5: 手工验收（需 relay + AdaLocal 配置）**

1. 启动 relay 与 AdaLocal，打开 relay 仪表盘。
2. 客户端列表出现 `client-<公网IP>-<本机主机名>-<本机私网IP>`；公网 IP 与私网 IP 与实际网卡/traceroute 结果一致。
3. 断开重连（停/启 AdaLocal），标识保持不变。
4. agent 日志出现「客户端接入: client-…」同格式标识，断开时对应 detach。
5. 旧版 v0.1.0 AdaLocal（不带 `privateIP`）连同一 relay：正常注册，标识省略私网段。

**Expected:** 以上五项全部符合；若有偏差，记录并回到对应任务修复。

---

## Self-Review

- Spec §5.1/§5.2 → Task 1 Step 5/7（格式与回退）、Step 17（文档）。
- Spec §5.3 → Task 1 Step 1-3（Go 字段）、Task 2 Step 1-3（Swift 字段）。
- Spec §5.4 → Task 3 Step 1-4。
- Spec §5.5 → Task 1 Step 9-12（唯一后缀）、Step 13-16（接线）。
- Spec §5.6 → Task 1 Step 13-16（集成断言）、Task 4 Step 5。
- Spec §6 → Task 1 Step 18、Task 2 Step 12、Task 3 Step 8、Task 4。
- 类型一致性：`buildClientID` / `AddClient` / `privateIP` / `privateIPProvider` 在各自 Interfaces 与后续任务中一致。
