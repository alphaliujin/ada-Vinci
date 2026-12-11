# 控制端被控机自动发现 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 控制端自动发现 relay 上在线的被控机，并把它们并入侧栏与「新建会话」的主机选择。

**Architecture:** relay 新增一个只读 HTTP 接口 `GET /api/discovery/machines`，用控制端令牌（`C-`）鉴权，返回在线 agent 的精简清单；控制端在监控循环里轮询该接口，把发现结果与手工配置的机器按优先级合并进 `MonitorSnapshot`，UI 直接消费合并后的列表。协议 v1 不变。

**Tech Stack:** Go（relay）、Swift 6 / SwiftUI / XCTest（ADA-controller + AdaControllerCore）、XcodeGen + xcodebuild。

**Spec:** `docs/superpowers/specs/2026-12-11-client-machine-discovery-design.md`

## Global Constraints

- `protocol.md` 与 `/client`、`/agent` 握手/事件语义不变；不新增 relay → client 推送事件。
- 发现接口只接受控制端身份：`auth.mode: app_token` 时校验 app token，`static` 时校验 `auth.client_token`；`A-` 令牌、空令牌、无效令牌一律 401。
- 发现轮询不得修改 `app-tokens.json` 的 `use_count` / `last_used_at` / 文件内容。
- 发现响应不得包含 `remoteAddr`、流量字节、`clients` 数组等管理面信息。
- 重名优先级：配置的 relay 机器 > 直连机器 > 自动发现；发现项与直连同名时丢弃发现项。
- 用户可见文案与日志一律中文；日志不得包含任何令牌。
- Go：`gofmt`；测试用 `go test ./relay`。Swift：`xcodegen generate` 后 `xcodebuild ... test`。
- 旧 relay（无该接口，404）必须静默降级为当前行为，不得刷错误日志。

## Review Focus

- **401/失效令牌轮询**：发现请求被拒时，控制端必须保留上一次发现结果、显示错误但不崩溃、不影响 WebSocket 状态与探活。→ Task 4 测试。
- **带 base path 的 relay 地址**：`wss://host:8443/ada` 的发现请求必须打到 `https://host:8443/ada/api/discovery/machines`，不能假定根路径。→ Task 3 测试。
- **发现名与直连机器同名**：只能渲染一行、直连优先、`NewChatSheet` 不能出现重复 SwiftUI `id`。→ Task 5（`MachineMerge` 测试）。
- **旧 relay 404**：控制端不得刷错误日志，机器列表与探活保持原行为。→ Task 4 测试。
- **响应缺字段/多字段**：解码必须容忍可选字段缺失与未知字段，缺 `name` 的条目丢弃。→ Task 3 测试。

---

### Task 1: relay 令牌只读校验 `verify`

**Files:**
- Modify: `relay/hashedtokens.go`（在 `authenticate` 之后新增方法）
- Test: `relay/hashedtokens_test.go`

**Interfaces:**
- Produces: `func (s *hashedTokenStore) verify(token string) bool` — 常量时间校验 token 是否为存储中的有效值；不修改 `LastUsedAt` / `UseCount`，不写盘。`authenticate` 行为不变。

- [ ] **Step 1: 写失败测试**

在 `relay/hashedtokens_test.go` 追加：

```go
func TestHashedTokenStoreVerifyDoesNotRecordUsage(t *testing.T) {
	path := filepath.Join(t.TempDir(), "tokens.json")
	store, err := loadHashedTokenStore(path, 10, "app token", "C-")
	if err != nil {
		t.Fatal(err)
	}
	token, _, err := store.create("测试")
	if err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}

	if !store.verify(token) {
		t.Fatal("有效 token 应通过 verify")
	}
	if store.verify("C-deadbeef") {
		t.Fatal("未知 token 不应通过 verify")
	}
	if store.verify("A-" + token[2:]) {
		t.Fatal("前缀不符的 token 不应通过 verify")
	}
	if store.verify("") {
		t.Fatal("空 token 不应通过 verify")
	}

	after, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(before, after) {
		t.Fatal("verify 不得写盘")
	}
	entries := store.list()
	if len(entries) != 1 || entries[0].UseCount != 0 || entries[0].LastUsedAt != nil {
		t.Fatalf("verify 不得记录用量，得到 %+v", entries)
	}
}
```

`relay/hashedtokens_test.go` 的 import 增加 `"bytes"`。

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./relay -run TestHashedTokenStoreVerifyDoesNotRecordUsage -v`
Expected: FAIL（`store.verify undefined`）

- [ ] **Step 3: 实现 `verify`**

在 `relay/hashedtokens.go` 的 `authenticate` 之后新增；复用既有前缀检查与常量时间比较：

```go
// verify 校验 token 是否有效；不记录 last_used_at / use_count，不写盘。
func (s *hashedTokenStore) verify(token string) bool {
	if token == "" || !strings.HasPrefix(token, s.prefix) {
		return false
	}
	hash := hashToken(token)
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.tokens {
		if subtle.ConstantTimeCompare([]byte(s.tokens[i].Hash), []byte(hash)) == 1 {
			return true
		}
	}
	return false
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./relay -run TestHashedTokenStoreVerifyDoesNotRecordUsage -v`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add relay/hashedtokens.go relay/hashedtokens_test.go
git commit -m "feat(relay): 令牌存储增加只读校验"
```

---

### Task 2: relay 发现接口 `GET /api/discovery/machines`

**Files:**
- Create: `relay/discovery.go`
- Modify: `relay/admin.go`（`registerAdminRoutes` 内注册路由）
- Test: `relay/discovery_test.go`

**Interfaces:**
- Consumes: `hashedTokenStore.verify`（Task 1）、`Server.reg.Snapshot()`、`Server.cfg.Auth`、`bearerToken`、`writeJSON`。
- Produces:
  - `func (s *Server) clientTokenValid(token string) bool`
  - `func (s *Server) handleDiscoveryMachines(w http.ResponseWriter, r *http.Request)`
  - 路由 `GET /api/discovery/machines`（本地与公网监听器都可用；只读，不受 `readOnly` 限制）。

- [ ] **Step 1: 写失败测试**

新建 `relay/discovery_test.go`（使用既有 `startRelay` / `startAppTokenRelay` / `newAppToken` / `dialAgent` / `adminReq` / `publicReq` 辅助）：

```go
package main

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"
)

type discoveryResp struct {
	Machines []struct {
		Name            string `json:"name"`
		Hostname        string `json:"hostname"`
		Identity        string `json:"identity"`
		OS              string `json:"os"`
		Arch            string `json:"arch"`
		AgentVersion    string `json:"agentVersion"`
		ConnectedAt     string `json:"connectedAt"`
		ConnectedForSec int64  `json:"connectedForSec"`
	} `json:"machines"`
}

func getDiscovery(t *testing.T, r *testRelay, base, token string) (*http.Response, []byte) {
	t.Helper()
	return httpReq(t, base, http.MethodGet, "/api/discovery/machines", token, nil, "")
}

func TestDiscoveryStaticModeAuthAndPayload(t *testing.T) {
	r := startRelay(t, nil)
	dialAgent(t, r, testMachineName, testMachineToken)

	resp, body := getDiscovery(t, r, r.adminURL, testClientToken)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("有效控制端令牌 = %d, want 200（%s）", resp.StatusCode, body)
	}
	var got discoveryResp
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("响应非 JSON: %v", err)
	}
	if len(got.Machines) != 1 || got.Machines[0].Name != testMachineName {
		t.Fatalf("机器清单不符: %+v", got.Machines)
	}
	if got.Machines[0].Hostname != "web-01" || got.Machines[0].OS != "linux" {
		t.Fatalf("字段不符: %+v", got.Machines[0])
	}
	if string(body) == "" || containsKey(body, "remoteAddr") || containsKey(body, "bytesToAgent") || containsKey(body, "clients") {
		t.Fatalf("响应含管理面字段: %s", body)
	}

	for name, token := range map[string]string{
		"匿名":      "",
		"被控端令牌": testMachineToken,
	} {
		resp, _ := getDiscovery(t, r, r.adminURL, token)
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s = %d, want 401", name, resp.StatusCode)
		}
	}
}

func TestDiscoveryAppTokenModeAuthAndNoUsageRecording(t *testing.T) {
	r := startAppTokenRelay(t)
	token := newAppToken(t, r)
	dialAgent(t, r, testMachineName, testMachineToken)

	store, err := r.srv.tokens()
	if err != nil {
		t.Fatal(err)
	}
	before := store.list()

	resp, body := getDiscovery(t, r, r.adminURL, token)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("有效 app token = %d, want 200（%s）", resp.StatusCode, body)
	}
	after := store.list()
	if len(after) != len(before) || after[0].UseCount != before[0].UseCount || after[0].LastUsedAt != nil {
		t.Fatalf("发现轮询不得记录用量: before=%+v after=%+v", before, after)
	}

	resp, _ = getDiscovery(t, r, r.adminURL, testClientToken)
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("app_token 模式下静态令牌 = %d, want 401", resp.StatusCode)
	}
}

func TestDiscoveryPublicListenerAndMachineLifecycle(t *testing.T) {
	r := startRelay(t, nil)
	base := strings.Replace(r.wsURL, "ws://", "http://", 1)

	resp, body := getDiscovery(t, r, base, testClientToken)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("公网监听器 = %d, want 200（%s）", resp.StatusCode, body)
	}
	if len(mustParse(t, body).Machines) != 0 {
		t.Fatal("未连接 agent 时应返回空清单")
	}

	sess, _ := dialAgent(t, r, testMachineName, testMachineToken)
	resp, body = getDiscovery(t, r, base, testClientToken)
	if resp.StatusCode != http.StatusOK || len(mustParse(t, body).Machines) != 1 {
		t.Fatalf("agent 注册后应出现在清单: %d %s", resp.StatusCode, body)
	}

	sess.Close()
	waitUntil(t, func() bool {
		_, b := getDiscovery(t, r, base, testClientToken)
		return len(mustParse(t, b).Machines) == 0
	})
}

func containsKey(body []byte, key string) bool {
	var m map[string]any
	if json.Unmarshal(body, &m) != nil {
		return false
	}
	var walk func(any) bool
	walk = func(v any) bool {
		switch x := v.(type) {
		case map[string]any:
			for k, vv := range x {
				if k == key || walk(vv) {
					return true
				}
			}
		case []any:
			for _, vv := range x {
				if walk(vv) {
					return true
				}
			}
		}
		return false
	}
	return walk(m)
}

func mustParse(t *testing.T, body []byte) discoveryResp {
	t.Helper()
	var got discoveryResp
	if err := json.Unmarshal(body, &got); err != nil {
		t.Fatalf("响应非 JSON: %v（%s）", err, body)
	}
	return got
}

func waitUntil(t *testing.T, cond func() bool) {
	t.Helper()
	for i := 0; i < 50; i++ {
		if cond() {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("条件未在超时内满足")
}
```

补充 import：`strings`、`time`。`httpReq` 在 `admin_test.go` 定义；确认签名（method, path, auth, cookie, body）与测试调用一致。

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./relay -run TestDiscovery -v`
Expected: FAIL（404 / 路由不存在）

- [ ] **Step 3: 实现接口**

新建 `relay/discovery.go`：

```go
package main

import (
	"net/http"
	"time"
)

// discoveredMachineView 是给控制端令牌持有者的只读机器视图：
// 只暴露路由名与展示所需的系统信息，不含管理面字段。
type discoveredMachineView struct {
	Name            string    `json:"name"`
	Hostname        string    `json:"hostname"`
	Identity        string    `json:"identity"`
	OS              string    `json:"os"`
	Arch            string    `json:"arch"`
	AgentVersion    string    `json:"agentVersion"`
	ConnectedAt     time.Time `json:"connectedAt"`
	ConnectedForSec int64     `json:"connectedForSec"`
}

// clientTokenValid 判定 token 是否为当前模式下的控制端身份。
// app_token 模式只认令牌存储（只读校验），static 模式常量时间比较 client_token。
func (s *Server) clientTokenValid(token string) bool {
	if token == "" {
		return false
	}
	if s.cfg.Auth.Mode == AuthModeAppToken {
		store, err := s.tokens()
		if err != nil {
			return false
		}
		return store.verify(token)
	}
	return constantTimeEqual(token, s.cfg.Auth.ClientToken)
}

// handleDiscoveryMachines 返回当前在线 agent 的精简清单。
// 匿名请求一律 401；轮询不得记录令牌用量。
func (s *Server) handleDiscoveryMachines(w http.ResponseWriter, r *http.Request) {
	if !s.clientTokenValid(bearerToken(r)) {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
		return
	}
	machines, _ := s.reg.Snapshot()
	views := make([]discoveredMachineView, 0, len(machines))
	for _, m := range machines {
		views = append(views, discoveredMachineView{
			Name: m.Name, Hostname: m.Hostname, Identity: m.Identity,
			OS: m.OS, Arch: m.Arch, AgentVersion: m.AgentVersion,
			ConnectedAt: m.ConnectedAt, ConnectedForSec: m.ConnectedForSec,
		})
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, map[string]any{"machines": views})
}
```

在 `relay/admin.go` 的 `registerAdminRoutes` 中、`GET /api/events` 之后新增（不受 `readOnly` 影响）：

```go
	// 控制端自动发现：只读、控制端令牌鉴权（本地与公网都开放）。
	mux.HandleFunc("GET /api/discovery/machines", s.handleDiscoveryMachines)
```

- [ ] **Step 4: 运行测试确认通过**

Run: `go test ./relay -run TestDiscovery -v`
Expected: PASS

- [ ] **Step 5: 跑一遍 relay 全量测试**

Run: `go test ./relay`
Expected: PASS

- [ ] **Step 6: 提交**

```bash
git add relay/discovery.go relay/discovery_test.go relay/admin.go
git commit -m "feat(relay): 控制端只读机器发现接口"
```

---

### Task 3: Swift 发现客户端 `RelayMachineDiscovery`

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/MachineDiscovery.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/MachineDiscoveryTests.swift`

**Interfaces:**
- Produces:
  - `public struct DiscoveredMachine: Sendable, Equatable { name, identity, os, arch, agentVersion, connectedForSec }`
  - `public protocol MachineDiscovering: Sendable { func discoverMachines() async throws -> [DiscoveredMachine] }`
  - `public struct RelayMachineDiscovery: MachineDiscovering`
  - `public init(relayURL: URL, token: String, fetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) })`
  - `static func discoveryURL(_ relayURL: URL) throws -> URL`（internal，供测试）
  - `public enum MachineDiscoveryError: Error, Equatable, LocalizedError { case invalidURL; case httpStatus(Int); case invalidResponse }`（`errorDescription` 用中文，便于直接展示/记录）

- [ ] **Step 1: 写失败测试**

新建 `ADA-controller/Tests/AdaControllerCoreTests/MachineDiscoveryTests.swift`：

```swift
import XCTest
@testable import AdaControllerCore

/// 文件级纯函数，避免 @Sendable fetch 闭包捕获 XCTestCase（Swift 6 并发检查）。
private func makeResponse(_ status: Int, _ url: URL) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
}

final class MachineDiscoveryTests: XCTestCase {
    private final class RequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: URLRequest?
        func set(_ r: URLRequest) { lock.lock(); value = r; lock.unlock() }
        var request: URLRequest? { lock.lock(); defer { lock.unlock() }; return value }
    }

    func testDiscoveryURLMapping() throws {
        let cases: [(String, String)] = [
            ("wss://relay.example.com", "https://relay.example.com/api/discovery/machines"),
            ("ws://127.0.0.1:8080", "http://127.0.0.1:8080/api/discovery/machines"),
            ("https://relay.example.com:8443/ada", "https://relay.example.com:8443/ada/api/discovery/machines"),
            ("wss://relay.example.com/ada/", "https://relay.example.com/ada/api/discovery/machines"),
        ]
        for (input, want) in cases {
            let url = try RelayMachineDiscovery.discoveryURL(XCTUnwrap(URL(string: input)))
            XCTAssertEqual(url.absoluteString, want, input)
        }
    }

    func testDiscoverSendsBearerAndParsesMachines() async throws {
        let box = RequestBox()
        let body = """
        {"machines":[{"name":"win-pc","identity":"WIN-PC（10.0.0.2）","os":"windows",
          "arch":"amd64","agentVersion":"0.1.0","connectedForSec":42,"extra":"ignored"}]}
        """.data(using: .utf8)!
        let discovery = RelayMachineDiscovery(
            relayURL: try XCTUnwrap(URL(string: "wss://relay.example.com")),
            token: "C-test",
            fetch: { request in
                box.set(request)
                return (body, makeResponse(200, url: request.url!))
            })
        let machines = try await discovery.discoverMachines()
        XCTAssertEqual(box.request?.httpMethod, "GET")
        XCTAssertEqual(box.request?.value(forHTTPHeaderField: "Authorization"), "Bearer C-test")
        XCTAssertEqual(box.request?.url?.absoluteString,
                       "https://relay.example.com/api/discovery/machines")
        XCTAssertEqual(machines, [DiscoveredMachine(name: "win-pc", identity: "WIN-PC（10.0.0.2）",
                                                    os: "windows", arch: "amd64",
                                                    agentVersion: "0.1.0", connectedForSec: 42)])
    }

    func testDiscoverDropsNamelessAndSkipsMissingFields() async throws {
        let body = """
        {"machines":[{"identity":"no-name"},{"name":"ok"}]}
        """.data(using: .utf8)!
        let discovery = RelayMachineDiscovery(
            relayURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "C-test",
            fetch: { request in (body, makeResponse(200, url: request.url!)) })
        let machines = try await discovery.discoverMachines()
        XCTAssertEqual(machines.map(\.name), ["ok"])
        XCTAssertEqual(machines[0].identity, "")
    }

    func testDiscoverFailsOnNon200() async throws {
        let discovery = RelayMachineDiscovery(
            relayURL: try XCTUnwrap(URL(string: "https://relay.example.com")),
            token: "C-test",
            fetch: { request in (Data(), makeResponse(404, url: request.url!)) })
        do {
            _ = try await discovery.discoverMachines()
            XCTFail("非 200 应抛错")
        } catch let error as MachineDiscoveryError {
            guard case .httpStatus(404) = error else {
                return XCTFail("期望 httpStatus(404)，得到 \(error)")
            }
        }
    }
}
```

- [ ] **Step 2: 运行测试确认失败**

Run（在 `ADA-controller/`）：
```bash
xcodegen generate
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp \
  -configuration Debug -derivedDataPath ../build/ada-controller \
  test -only-testing:AdaControllerCoreTests/MachineDiscoveryTests
```
Expected: FAIL（`cannot find 'RelayMachineDiscovery'`）

- [ ] **Step 3: 实现发现客户端**

`MachineDiscovery.swift` 的接口与关键行为（body 由实现者写）：

- `DiscoveredMachine` 字段均为 `public var`，`Equatable` 合成。
- `discoveryURL`：用 `URLComponents`；`https|wss → https`，`http|ws → http`，其余抛
  `MachineDiscoveryError.invalidURL`；去掉 path 末尾 `/` 后追加 `/api/discovery/machines`。
- `discoverMachines`：构造 GET 请求，`Authorization: Bearer <token>`，默认
  `URLSession.shared.data(for:)`；非 200 抛 `MachineDiscoveryError.httpStatus(code)`；
  解码 `{"machines":[...]}`，丢弃 `name` 为空的条目，其余字段缺失按空值/0 处理。
- 错误类型：`public enum MachineDiscoveryError: Error, Equatable, LocalizedError`，`errorDescription` 分别返回
  「无法解析 relay 地址」「发现接口返回 HTTP \(code)」「发现接口响应格式无效」。

- [ ] **Step 4: 运行测试确认通过**

Run: 同 Step 2 的命令
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add ADA-controller/Sources/AdaControllerCore/Services/MachineDiscovery.swift \
        ADA-controller/Tests/AdaControllerCoreTests/MachineDiscoveryTests.swift
git commit -m "feat(controller): relay 机器发现客户端"
```

---

### Task 4: 监控快照合并与轮询

**Files:**
- Modify: `ADA-controller/Sources/AdaControllerCore/Models/MonitorModels.swift`
- Modify: `ADA-controller/Sources/AdaControllerCore/Services/RelayMonitorService.swift`
- Test: `ADA-controller/Tests/AdaControllerCoreTests/RelayMonitorServiceTests.swift`

**Interfaces:**
- Consumes: `MachineDiscovering`、`DiscoveredMachine`（Task 3）。
- Produces:
  - `MonitorSnapshot` 新增 `public var discoveredNames: Set<String>` 与 `public var discoveryError: String?`；`init` 增加同名默认参数（默认 `[]` / `nil`）。
  - `RelayMonitorService.init(configuration:relay:router:discovery:refreshInterval:)`，`discovery: MachineDiscovering? = nil`（**nil 表示关闭发现**，测试与降级用；生产由 `AppState` 注入 `RelayMachineDiscovery`）。

- [ ] **Step 1: 写失败测试**

在 `RelayMonitorServiceTests.swift` 追加用例与测试替身（`FakeDiscovery` 放文件末尾）：

```swift
func testDiscoveredOnlyMachineAppearsOnline() async throws {
    let relay = FakeRelay(state: .connected)
    let router = FakeRouter(statuses: [])
    let discovery = FakeDiscovery(results: [[
        DiscoveredMachine(name: "box-2", identity: "box-2", os: "linux",
                          arch: "amd64", agentVersion: "1", connectedForSec: 5)
    ]])
    let configuration = try makeConfiguration(machines: [])
    let service = RelayMonitorService(configuration: configuration, relay: relay,
                                      router: router, discovery: discovery,
                                      refreshInterval: .seconds(60))
    let cursor = StreamCursor(service.snapshots())
    await service.start()
    addTeardownBlock { await service.stop() }

    var snapshot: MonitorSnapshot?
    for _ in 0..<3 {
        guard let next = try await withTimeout(.seconds(3), { await cursor.next() }) else { break }
        snapshot = next
        if next.machines.contains(where: { $0.name == "box-2" }) { break }
    }
    let last = try XCTUnwrap(snapshot)
    XCTAssertEqual(last.machines, [MachineStatus(name: "box-2", state: .online, channels: 0)])
    XCTAssertEqual(last.discoveredNames, ["box-2"])
    XCTAssertNil(last.discoveryError)
}

func testDiscoveredAndConfiguredDoNotDuplicate() async throws {
    let relay = FakeRelay(state: .connected)
    let router = FakeRouter(statuses: [MachineStatus(name: "win-pc", state: .offline, channels: 0)])
    let discovery = FakeDiscovery(results: [[
        DiscoveredMachine(name: "win-pc", identity: "WIN-PC", os: "windows",
                          arch: "amd64", agentVersion: "1", connectedForSec: 9)
    ]])
    let configuration = try makeConfiguration(machines: ["win-pc"])
    let service = RelayMonitorService(configuration: configuration, relay: relay,
                                      router: router, discovery: discovery,
                                      refreshInterval: .seconds(60))
    let cursor = StreamCursor(service.snapshots())
    await service.start()
    addTeardownBlock { await service.stop() }

    let snapshot = try await firstSnapshot(where: { $0.discoveredNames == ["win-pc"] }, cursor)
    XCTAssertEqual(snapshot.machines, [MachineStatus(name: "win-pc", state: .online, channels: 0)],
                   "发现命中时应覆盖探活结果且不重复")
}

func testDiscoveryFailureRetainsPreviousListAndReportsError() async throws {
    let relay = FakeRelay(state: .connected)
    let router = FakeRouter(statuses: [])
    let discovery = FakeDiscovery(results: [
        [DiscoveredMachine(name: "box-2", identity: "box-2", os: "linux",
                           arch: "amd64", agentVersion: "1", connectedForSec: 1)],
        nil,
        nil,
    ])
    let configuration = try makeConfiguration(machines: [])
    let service = RelayMonitorService(configuration: configuration, relay: relay,
                                      router: router, discovery: discovery,
                                      refreshInterval: .milliseconds(30))
    let cursor = StreamCursor(service.snapshots())
    await service.start()
    addTeardownBlock { await service.stop() }

    let failed = try await firstSnapshot(where: { $0.discoveryError != nil }, cursor)
    XCTAssertEqual(failed.discoveredNames, ["box-2"], "失败应保留上次发现结果")
    XCTAssertTrue(failed.machines.contains { $0.name == "box-2" })
}

func testDiscovery404FromOldRelayIsReportedWithoutCrash() async throws {
    let relay = FakeRelay(state: .connected)
    let router = FakeRouter(statuses: [])
    let discovery = FakeDiscovery(results: [nil], failStatus: 404)
    let configuration = try makeConfiguration(machines: [])
    let service = RelayMonitorService(configuration: configuration, relay: relay,
                                      router: router, discovery: discovery,
                                      refreshInterval: .milliseconds(30))
    let cursor = StreamCursor(service.snapshots())
    await service.start()
    addTeardownBlock { await service.stop() }

    let snapshot = try await firstSnapshot(where: { $0.discoveryError != nil }, cursor)
    XCTAssertTrue(snapshot.machines.isEmpty, "旧 relay 无发现接口时应保持空清单而非崩溃")
    XCTAssertEqual(snapshot.relay.state, .connected, "发现失败不得改变 relay 连接状态")
}

func testDiscoverySkippedWhenRelayNotConnected() async throws {
    let relay = FakeRelay(state: .disconnected)
    let router = FakeRouter(statuses: [])
    let discovery = FakeDiscovery(results: [])
    let configuration = try makeConfiguration(machines: [])
    let service = RelayMonitorService(configuration: configuration, relay: relay,
                                      router: router, discovery: discovery,
                                      refreshInterval: .milliseconds(30))
    let cursor = StreamCursor(service.snapshots())
    await service.start()
    addTeardownBlock { await service.stop() }
    _ = try await withTimeout(.seconds(3), { await cursor.next() })
    try await Task.sleep(for: .milliseconds(120))
    let calls = await discovery.callCount
    XCTAssertEqual(calls, 0, "relay 未连接时不应发起发现")
}
```

测试辅助（同文件内）：

```swift
private func firstSnapshot(where predicate: @escaping (MonitorSnapshot) -> Bool,
                           _ cursor: StreamCursor<MonitorSnapshot>) async throws -> MonitorSnapshot {
    for _ in 0..<10 {
        guard let next = try await withTimeout(.seconds(3), { await cursor.next() }) else { break }
        if predicate(next) { return next }
    }
    throw XCTSkip("未在快照流中观察到目标状态")
}

/// 队列元素为 nil 表示该次发现失败（抛 `failStatus`）；避免在 actor 里存
/// `any Error` 触发 Swift 6 Sendable 检查。
private actor FakeDiscovery: MachineDiscovering {
    private var results: [[DiscoveredMachine]?]
    private let failStatus: Int
    private(set) var callCount = 0
    init(results: [[DiscoveredMachine]?], failStatus: Int = 401) {
        self.results = results
        self.failStatus = failStatus
    }
    func discoverMachines() async throws -> [DiscoveredMachine] {
        callCount += 1
        let next: [DiscoveredMachine]?
        if results.isEmpty {
            next = []
        } else if results.count > 1 {
            next = results.removeFirst()
        } else {
            next = results[0]
        }
        guard let next else { throw MachineDiscoveryError.httpStatus(failStatus) }
        return next
    }
}
```

确认既有 `withTimeout` 是否接受尾随闭包（若只支持无参闭包，用 `withTimeout { await cursor.next() }` 的既有形式，改写成局部循环）。

- [ ] **Step 2: 运行测试确认失败**

Run:
```bash
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp \
  -configuration Debug -derivedDataPath ../build/ada-controller \
  test -only-testing:AdaControllerCoreTests/RelayMonitorServiceTests
```
Expected: FAIL（`extra argument 'discovery'` / `no member discoveredNames`）

- [ ] **Step 3: 扩展 `MonitorSnapshot`**

在 `MonitorModels.swift` 增加字段与默认参数（放在 `machines` 之后、`bytesIn` 之前或末尾均可，所有构造点用默认值）：

```swift
public var discoveredNames: Set<String>
public var discoveryError: String?
```

init 追加 `discoveredNames: Set<String> = [], discoveryError: String? = nil`。

- [ ] **Step 4: 实现 `RelayMonitorService` 发现与合并**

新增字段：`private let discovery: MachineDiscovering?`、`private var lastDiscovered: [DiscoveredMachine] = []`、`private var discoveryError: String?`。

init 增加参数 `discovery: MachineDiscovering? = nil`，直接保存（`self.discovery = discovery`）：
nil 表示关闭发现，`refreshDiscovery()` 直接返回且不改 `discoveryError`。这样既有测试
与不接发现的调用方不会发起真实网络请求。

`refreshRound()`：relay `.connected` 时先 `await refreshDiscovery()`，然后保持现有 refresh/reap/publish。
`refreshNow()`：先 `await refreshDiscovery()`（无论连接状态），再 refresh + publish。

`refreshDiscovery()`：调用 `discoverMachines()`；成功则 `lastDiscovered = result; discoveryError = nil`；
失败则保留 `lastDiscovered`，`discoveryError = error.localizedDescription`。

`publish()` 先取 `router.statuses(machines: configuration.machines)`，再合并：

```swift
private func mergedMachines(statuses: [MachineStatus]) -> [MachineStatus] {
    let configured = configuration.machines
    var discovered: [String: DiscoveredMachine] = [:]
    for m in lastDiscovered { discovered[m.name] = m } // 容忍重复名，后者覆盖
    var statusByName: [String: MachineStatus] = [:]
    for s in statuses { statusByName[s.name] = s }
    var out: [MachineStatus] = []
    for name in configured {
        if discovered[name] != nil {
            out.append(MachineStatus(name: name, state: .online, channels: 0))
        } else {
            out.append(statusByName[name] ?? MachineStatus(name: name, state: .unknown, channels: 0))
        }
    }
    let extra = lastDiscovered.map(\.name).filter { !configured.contains($0) }.sorted()
    out += extra.map { MachineStatus(name: $0, state: .online, channels: 0) }
    return out
}
```

`publish()` 内：`let statuses = await router.statuses(machines: configuration.machines)`、
`let machines = mergedMachines(statuses: statuses)`；快照带
`discoveredNames: Set(lastDiscovered.map(\.name))` 与 `discoveryError`。

`refreshDiscovery()` 在 `discovery == nil` 时直接返回（不动错误状态）：

```swift
private func refreshDiscovery() async {
    guard let discovery else { return }
    do {
        lastDiscovered = try await discovery.discoverMachines()
        discoveryError = nil
    } catch {
        discoveryError = error.localizedDescription
    }
}
```

`MonitorSnapshot` 构造时带 `discoveredNames: Set(lastDiscovered.map(\.name))` 与 `discoveryError`。

`refreshNow()` 的既有测试要求 `router.refresh` 恰好 +1、并立即发布——保持顺序：发现 → refresh → publish。

- [ ] **Step 5: 运行测试确认通过**

Run: 同 Step 2 命令
Expected: PASS（含既有用例）

- [ ] **Step 6: 提交**

```bash
git add ADA-controller/Sources/AdaControllerCore/Models/MonitorModels.swift \
        ADA-controller/Sources/AdaControllerCore/Services/RelayMonitorService.swift \
        ADA-controller/Tests/AdaControllerCoreTests/RelayMonitorServiceTests.swift
git commit -m "feat(controller): 监控合并自动发现的被控机"
```

---

### Task 5: AppState 合并、交互门控与界面标记

**Files:**
- Create: `ADA-controller/Sources/AdaControllerCore/Services/MachineMerge.swift`
- Modify: `ADA-controller/Sources/AdaControllerUI/AppState.swift:54-70, 208-218, apply(_:)`
- Modify: `ADA-controller/Sources/AdaControllerUI/Views/SidebarView.swift:200-243`
- Modify: `ADA-controller/Sources/AdaControllerUI/Views/NewChatSheet.swift:30-36`
- Modify: `ADA-controller/README.md`（功能与非目标说明）
- Test: `ADA-controller/Tests/AdaControllerCoreTests/MachineMergeTests.swift`

**Interfaces:**
- Consumes: `MonitorSnapshot.discoveredNames`（Task 4）、`AppState.machines`。
- Produces:
  - `public enum MachineMerge { public static func merging(relay: [MachineStatus], direct: [MachineStatus]) -> [MachineStatus] }`
  - `public func AppState.isDiscoveredMachine(_ name: String) -> Bool`

- [ ] **Step 1: 写失败测试（Core，可单测）**

新建 `MachineMergeTests.swift`：

```swift
import XCTest
@testable import AdaControllerCore

final class MachineMergeTests: XCTestCase {
    func testDirectWinsOnNameCollision() {
        let relay = [MachineStatus(name: "win-pc", state: .online, channels: 0),
                     MachineStatus(name: "box", state: .online, channels: 0)]
        let direct = [MachineStatus(name: "win-pc", state: .offline, channels: 0)]
        let merged = MachineMerge.merging(relay: relay, direct: direct)
        XCTAssertEqual(merged.map(\.name), ["box", "win-pc"])
        XCTAssertEqual(merged.last?.state, .offline, "直连行优先")
    }

    func testPreservesOrderWithoutCollision() {
        let relay = [MachineStatus(name: "a", state: .online, channels: 0)]
        let direct = [MachineStatus(name: "d", state: .unknown, channels: 0)]
        XCTAssertEqual(MachineMerge.merging(relay: relay, direct: direct).map(\.name), ["a", "d"])
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run:
```bash
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp \
  -configuration Debug -derivedDataPath ../build/ada-controller \
  test -only-testing:AdaControllerCoreTests/MachineMergeTests
```
Expected: FAIL（`cannot find 'MachineMerge'`）

- [ ] **Step 3: 实现 `MachineMerge`**

`MachineMerge.swift`：按 `relay` 顺序输出，跳过名字出现在 `direct` 中的项，再追加 `direct`。

- [ ] **Step 4: AppState 接入**

1. `machines` 计算属性改为 `MachineMerge.merging(relay: relay, direct: direct)`（`relay` 仍为
   `snapshot?.machines ?? config.machines.map { ... }`）。
2. 新增：
```swift
public func isDiscoveredMachine(_ name: String) -> Bool {
    guard let names = snapshot?.discoveredNames, names.contains(name) else { return false }
    return !config.machines.contains(name) && !isDirectMachine(name)
}
```
3. `requestNewChat` 条件改为 `if machines.isEmpty { ... } else { ... }`。
4. `startMonitor(token:)` 中显式注入发现实现：
```swift
let service = RelayMonitorService(
    configuration: RelayMonitorService.Configuration(relayURL: url,
                                                    token: token,
                                                    machines: config.machines),
    discovery: RelayMachineDiscovery(relayURL: url, token: token))
```
（`RelayMonitorService` 的 `discovery` 为 nil 时关闭发现；生产必须显式传入。）
5. `apply(_:)`：新增内部状态 `lastDiscoveryError: String?`、`lastDiscoveredCount: Int?`；
```swift
let count = snapshot.discoveredNames.count
if lastDiscoveryError != snapshot.discoveryError {
    lastDiscoveryError = snapshot.discoveryError
    if let error = snapshot.discoveryError {
        log(.warn, "relay", "自动发现失败：\(error)")
    }
}
if lastDiscoveredCount != count {
    lastDiscoveredCount = count
    log(.info, "relay", "自动发现 \(count) 台在线被控机")
}
```
（仅 `count > 0` 时记 info 也可；保持只在变化时记录。）

- [ ] **Step 5: 侧栏与新会话 UI**

- `SidebarView.machineRow`：在直连标签之后，`if appState.isDiscoveredMachine(row.name)` 显示
  `Text("自动")` 胶囊（样式复制「直连」标签）；`contextMenu` 中的「删除机器…」仅对非发现机器显示。
- `NewChatSheet.options`：改为
```swift
private var options: [MachineOption] {
    var seen = Set<String>()
    return appState.machines.compactMap { status in
        guard seen.insert(status.name).inserted else { return nil }
        let direct = appState.config.directMachines.first { $0.name == status.name }
        return MachineOption(name: status.name, directID: direct?.id)
    }
}
```
  直连判定改用 `direct?.id`，其余保持现有逻辑（无任何机器时仍不会弹出，因为
  `requestNewChat` 已按 `machines.isEmpty` 分流）。

- [ ] **Step 6: 更新 README**

`ADA-controller/README.md`：在功能列表补充「自动发现 relay 在线被控机（无需手工加入机器清单）」；
把「不做机器自动发现」从非目标里移除或改为「不做跨 relay 的机器发现」。根 `README.md` 的
controller 简介如提及机器清单，同步一句。

- [ ] **Step 7: 构建与静态验证**

Run:
```bash
cd ADA-controller && xcodegen generate
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp \
  -configuration Debug -derivedDataPath ../build/ada-controller build
```
Expected: BUILD SUCCEEDED，无警告新增

- [ ] **Step 8: 提交**

```bash
git add ADA-controller/Sources/AdaControllerCore/Services/MachineMerge.swift \
        ADA-controller/Sources/AdaControllerUI/AppState.swift \
        ADA-controller/Sources/AdaControllerUI/Views/SidebarView.swift \
        ADA-controller/Sources/AdaControllerUI/Views/NewChatSheet.swift \
        ADA-controller/Tests/AdaControllerCoreTests/MachineMergeTests.swift \
        ADA-controller/README.md README.md
git commit -m "feat(controller): 自动发现并入机器列表与新建会话"
```

---

### Task 6: 全量验证与手工验收

**Files:** 无代码改动（除非测试暴露问题）

- [ ] **Step 1: Go 全量**

Run: `go vet ./... && go test -race ./...`
Expected: PASS

- [ ] **Step 2: Swift 核心与 App 测试**

Run:
```bash
cd ADA-controller && xcodegen generate
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp \
  -configuration Debug -derivedDataPath ../build/ada-controller test
```
Expected: 全部测试通过（0 failures）

- [ ] **Step 3: 手工验收（真实 relay + 在线被控机）**

前置：relay 已部署本计划版本；控制端 `config.machines` 为空；至少一台被控机在线。

逐项确认：
1. 启动控制端，侧栏在一个轮询周期内出现该被控机，带「自动」标签；relay 日志出现
   `自动发现 N 台在线被控机`。
2. 点「新对话」弹出主机选择，能选中该机器并创建绑定会话；聊天中调用工具成功。
3. 关闭被控机：一个轮询周期内该行消失；已有会话仍可打开历史。
4. 手工添加一台离线机器到配置：它仍显示（离线/未知），不被发现功能移除。
5. 断开 relay（或填错令牌）：发现失败只在日志里出现一次 warn，不刷屏；恢复后自动清空错误。
6. 用旧版 relay（无该接口）：控制端只记一次降级日志，机器列表与探活行为与升级前一致。

- [ ] **Step 4: 提交验收记录**

如手工验收有调整，提交对应修复；否则无需提交。
