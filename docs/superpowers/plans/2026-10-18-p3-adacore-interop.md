# P3：AdaCore（Swift）与 Go↔Swift 互操作 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 新建 Swift 包 `AdaCore`，实现 protocol.md v1（帧编解码、通道多路复用、流控、wss 传输、agent/client 核心），并用 Go 侧互操作测试证明 Go relay ↔ Swift agent 的 exec、文件、tcp-forward 全链路一致。

**Architecture:** 三层 SwiftPM 包——`AdaProtocol`（纯协议与通道状态机，无网络）、`AdaTransport`（URLSessionWebSocketTask 传输、注册握手、心跳/退避）、`AdaAgent`/`AdaClient`（agent 工具引擎与客户端通道 API）。互操作测试放在 Go 仓库 `relay/` 下（`-tags interop`），启动进程内 Go relay，构建并拉起 Swift `adacore-agent` 子进程，复用现有 Go MCP 客户端做黑盒断言。

**Tech Stack:** Swift 6.4（SwiftPM，`swiftLanguageModes: [.v5]`）、macOS 14+、Foundation、URLSessionWebSocketTask、Network.framework、XCTest；Go 1.27、现有 relay harness。

## Global Constraints

- **protocol.md v1 冻结**：不得改动任何线格式、原因码、字段名、错误码；Swift 实现逐字对齐 Go。
- 帧 payload ≤ **32768** 字节；每通道每方向初始信用 **262144** 字节；NDJSON 单行上限 **64 MiB**（`64 << 20`）；exec 输出预算 **16 MiB**（`16 << 20`）。
- CLOSE 原因码：`0x0000 NORMAL / 0x0001 UNKNOWN_MACHINE / 0x0002 UNAUTHORIZED / 0x0003 REJECTED / 0x0004 OVERLOADED / 0x0005 PROTOCOL / 0x0006 OUTPUT_LIMIT`。
- JSON-RPC 错误码：`-32700` 解析失败、`-32601` 未知方法、`-32602` 参数非法、`-32603` 内部错误、`-32001` 超时/取消、`-32002` oldText 非唯一、`-32003` 目标不存在。
- token 只放 `Authorization: Bearer <token>` 头；不得出现在 URL、日志、错误消息。
- macOS agent 的 shell 语义固定 `/bin/sh -c`；`command` 字符串 + `args` 按 POSIX 单引号规则拼接。
- 不引入任何第三方 Swift 依赖；仅 Foundation/Network/Darwin。
- 互操作测试必须可跳过：非 darwin 或找不到 `swift` 时 `t.Skip`。
- 所有新代码遵守 TDD：先写失败测试 → 最小实现 → 通过 → 提交。提交信息沿用仓库中文风格。

---

## 文件结构

```
AdaCore/
  Package.swift
  Sources/
    AdaProtocol/
      Frame.swift            # 帧结构 + encode/decode + 常量
      CloseReason.swift      # 原因码 + CloseError
      ControlEvents.swift    # register/registered/attach/detach/error + AgentVersion
      OpenPayload.swift      # OPEN JSON 解析/编码
      Transport.swift        # Transport 协议 + TransportError
      SerialSender.swift     # 串行帧发送（保序）
      Channel.swift          # 通道状态机（流控/半关闭/写序列化）
      Session.swift          # 多路复用会话（路由/心跳/事件）
    AdaTransport/
      WSTransport.swift      # URLSessionWebSocketTask 传输
      Handshake.swift        # 连接 + 注册 + 致命错误分类
      Backoff.swift          # 指数退避
      Keepalive.swift        # 30s 心跳循环
    AdaAgent/
      Status.swift           # RelayState/AgentStatus
      MCP/
        NDJSON.swift         # 行读写（64 MiB 上限）
        RPC.swift            # JSON-RPC 请求/错误
        ToolRegistry.swift   # 工具注册表
        MCPServer.swift      # 读循环 + 串行 worker + 取消
      Tools/
        ShellQuote.swift     # POSIX 单引号拼接
        ProcessSpawner.swift # posix_spawn + 进程组
        OutputBudget.swift   # 16 MiB 合并预算
        ExecTool.swift       # exec 工具
        FileTools.swift      # 六个文件工具
      Forward.swift          # tcp-forward 桥接（NWConnection）
      Agent.swift            # 重连循环 + 通道路由
    AdaClient/
      Client.swift           # client 角色：连接/打开 exec 与 tcp-forward 通道
    adacore-agent/
      main.swift             # interop/P4 用的无 UI agent 入口（env 配置）
  Tests/
    TestSupport/
      PipeTransport.swift    # 共享测试传输（常规 target）
    AdaProtocolTests/
      FrameCodecTests.swift
      ControlEventsTests.swift
      SessionTests.swift
      FlowControlTests.swift
    AdaTransportTests/
      BackoffTests.swift
      HandshakeTests.swift
    AdaAgentTests/
      MCPServerTests.swift
      ExecToolTests.swift
      ExecTimeoutTests.swift
      FileToolsTests.swift
      ForwardTests.swift
      AgentTests.swift
    AdaClientTests/
      ClientTests.swift
relay/
  swift_interop_test.go      # //go:build interop && darwin
scripts/
  interop.sh                 # 一键构建 + 跑互操作测试
```

**任务顺序是依赖顺序，必须按序执行。** P3 明确不做（留给 P4/P5）：`process_list` / `process_kill` / `system_info`、AdaAgent.app 的 UI、AdaLocal.app 的 MCP stdio 桥与端口监听、打包/公证。P3 的 `AdaClient` 只提供通道级 API。

---

### Task 1: SwiftPM 骨架 + 帧编解码

**Files:**
- Create: `AdaCore/Package.swift`
- Create: `AdaCore/Sources/AdaProtocol/Frame.swift`
- Create: `AdaCore/Sources/AdaProtocol/CloseReason.swift`
- Create: `AdaCore/Tests/TestSupport/PipeTransport.swift`（本任务先建空目录占位，Task 3 填充）
- Create: `AdaCore/Tests/AdaProtocolTests/FrameCodecTests.swift`
- Modify: `.gitignore`（追加 `AdaCore/.build/`、`AdaCore/.swiftpm/`）

**Interfaces:**
- Produces: `FrameKind`、`Frame`、`ProtocolError`、`CloseReason`、`CloseError`；常量 `frameHeaderSize = 6`、`maxPayload = 32768`、`initialWindow = 262144`。

- [ ] **Step 1: 写失败测试**

`AdaCore/Tests/AdaProtocolTests/FrameCodecTests.swift`：

```swift
import XCTest
@testable import AdaProtocol

final class FrameCodecTests: XCTestCase {
    func testRoundtripAllKinds() throws {
        for kind in FrameKind.allCases {
            let f = Frame(kind: kind, channel: 7, payload: Data([0x01, 0x02, 0x03]))
            XCTAssertEqual(try Frame.decode(f.encode()), f)
        }
    }

    func testEncodeGoldenVector() {
        let f = Frame(kind: .data, channel: 1, payload: Data("hi".utf8))
        XCTAssertEqual(f.encode(), Data([0x02, 0x00, 0x00, 0x00, 0x00, 0x01, 0x68, 0x69]))
    }

    func testDecodeBigEndianChannel() throws {
        let raw = Data([0x02, 0x00, 0x7f, 0x00, 0x00, 0x01])
        XCTAssertEqual(try Frame.decode(raw).channel, 0x7f000001)
    }

    func testDecodeRejectsShortFrame() {
        XCTAssertThrowsError(try Frame.decode(Data([0x01, 0x00, 0x00]))) {
            XCTAssertEqual($0 as? ProtocolError, .shortFrame)
        }
    }

    func testDecodeRejectsUnknownKind() {
        XCTAssertThrowsError(try Frame.decode(Data([0x00, 0, 0, 0, 0, 0]))) {
            XCTAssertEqual($0 as? ProtocolError, .unknownKind(0))
        }
        XCTAssertThrowsError(try Frame.decode(Data([0x08, 0, 0, 0, 0, 0]))) {
            XCTAssertEqual($0 as? ProtocolError, .unknownKind(8))
        }
    }

    func testPayloadBoundary() throws {
        let ok = Frame(kind: .data, channel: 1, payload: Data(repeating: 0x41, count: maxPayload))
        XCTAssertEqual(try Frame.decode(ok.encode()).payload.count, maxPayload)
        let tooBig = Frame(kind: .data, channel: 1, payload: Data(repeating: 0x41, count: maxPayload + 1))
        XCTAssertThrowsError(try Frame.decode(tooBig.encode())) {
            XCTAssertEqual($0 as? ProtocolError, .tooLarge)
        }
    }

    func testFlagsZeroOnEncodeAndPreservedOnDecode() throws {
        let raw = Data([0x02, 0xff, 0, 0, 0, 1])
        XCTAssertEqual(try Frame.decode(raw).flags, 0xff) // 接收方忽略语义
        let encoded = Frame(kind: .data, channel: 1).encode()
        XCTAssertEqual(encoded[1], 0) // 发送方必须置 0
    }
}
```

- [ ] **Step 2: 运行测试确认失败**

Run: `cd AdaCore && swift test --filter FrameCodecTests`
Expected: 编译失败（`Frame`/`FrameKind` 不存在）。

- [ ] **Step 3: 最小实现**

`AdaCore/Package.swift`：

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AdaCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AdaProtocol", targets: ["AdaProtocol"]),
        .library(name: "AdaTransport", targets: ["AdaTransport"]),
        .library(name: "AdaAgent", targets: ["AdaAgent"]),
        .library(name: "AdaClient", targets: ["AdaClient"]),
        .executable(name: "adacore-agent", targets: ["adacore-agent"]),
    ],
    targets: [
        .target(name: "AdaProtocol"),
        .target(name: "AdaTransport", dependencies: ["AdaProtocol"]),
        .target(name: "AdaAgent", dependencies: ["AdaProtocol", "AdaTransport"]),
        .target(name: "AdaClient", dependencies: ["AdaProtocol", "AdaTransport"]),
        .executableTarget(name: "adacore-agent", dependencies: ["AdaAgent"]),
        .target(name: "TestSupport", dependencies: ["AdaProtocol"], path: "Tests/TestSupport"),
        .testTarget(name: "AdaProtocolTests", dependencies: ["AdaProtocol", "TestSupport"]),
        .testTarget(name: "AdaTransportTests", dependencies: ["AdaTransport", "TestSupport"]),
        .testTarget(name: "AdaAgentTests", dependencies: ["AdaAgent", "TestSupport"]),
        .testTarget(name: "AdaClientTests", dependencies: ["AdaClient", "TestSupport"]),
    ],
    swiftLanguageModes: [.v5]
)
```

> `Tests/TestSupport` 必须至少有一个 Swift 文件，否则 SwiftPM 报错——本任务 Step 3 同时创建 `Tests/TestSupport/Placeholder.swift`（`public enum TestSupportPlaceholder {}`），Task 3 用 `PipeTransport.swift` 替换它。

`AdaCore/Sources/AdaProtocol/Frame.swift`：

```swift
import Foundation

public let frameHeaderSize = 6
public let maxPayload = 32_768
public let initialWindow = 262_144

public enum FrameKind: UInt8, CaseIterable, Sendable {
    case open = 0x01
    case data = 0x02
    case close = 0x03
    case ping = 0x04
    case pong = 0x05
    case window = 0x06
    case event = 0x07
}

public enum ProtocolError: Error, Equatable, Sendable {
    case shortFrame
    case tooLarge
    case unknownKind(UInt8)
    case violation(String)
}

public struct Frame: Equatable, Sendable {
    public var kind: FrameKind
    public var flags: UInt8
    public var channel: UInt32
    public var payload: Data

    // flags 参数仅为解码对称保留；发送方一律置 0（protocol.md §3）。
    public init(kind: FrameKind, flags: UInt8 = 0, channel: UInt32 = 0, payload: Data = Data()) {
        self.kind = kind
        self.flags = flags & 0
        self.channel = channel
        self.payload = payload
    }

    public func encode() -> Data {
        var out = Data(capacity: frameHeaderSize + payload.count)
        out.append(kind.rawValue)
        out.append(0)
        out.append(UInt8((channel >> 24) & 0xff))
        out.append(UInt8((channel >> 16) & 0xff))
        out.append(UInt8((channel >> 8) & 0xff))
        out.append(UInt8(channel & 0xff))
        out.append(payload)
        return out
    }

    public static func decode(_ data: Data) throws -> Frame {
        guard data.count >= frameHeaderSize else { throw ProtocolError.shortFrame }
        let kindByte = data[data.startIndex]
        guard let kind = FrameKind(rawValue: kindByte) else {
            throw ProtocolError.unknownKind(kindByte)
        }
        guard data.count - frameHeaderSize <= maxPayload else { throw ProtocolError.tooLarge }
        let channel = UInt32(data[data.startIndex + 2]) << 24
            | UInt32(data[data.startIndex + 3]) << 16
            | UInt32(data[data.startIndex + 4]) << 8
            | UInt32(data[data.startIndex + 5])
        return Frame(kind: kind, flags: data[data.startIndex + 1], channel: channel,
                     payload: Data(data.dropFirst(frameHeaderSize)))
    }
}
```

`AdaCore/Sources/AdaProtocol/CloseReason.swift`：

```swift
import Foundation

public enum CloseReason: UInt16, Sendable {
    case normal = 0x0000
    case unknownMachine = 0x0001
    case unauthorized = 0x0002
    case rejected = 0x0003
    case overloaded = 0x0004
    case protocolViolation = 0x0005
    case outputLimit = 0x0006
}

public struct CloseError: Error, Equatable, Sendable {
    public let reason: CloseReason
    public init(_ reason: CloseReason) { self.reason = reason }
}

public func closeReasonData(_ reason: CloseReason) -> Data {
    Data([UInt8(reason.rawValue >> 8), UInt8(reason.rawValue & 0xff)])
}

public func closeReason(from payload: Data) -> CloseReason {
    guard payload.count == 2 else { return .protocolViolation }
    let raw = UInt16(payload[payload.startIndex]) << 8 | UInt16(payload[payload.startIndex + 1])
    return CloseReason(rawValue: raw) ?? .protocolViolation
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter FrameCodecTests`
Expected: PASS（7 tests）。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Package.swift AdaCore/Sources/AdaProtocol/Frame.swift \
  AdaCore/Sources/AdaProtocol/CloseReason.swift AdaCore/Tests/TestSupport/Placeholder.swift \
  AdaCore/Tests/AdaProtocolTests/FrameCodecTests.swift .gitignore
git commit -m "feat(adacore): SwiftPM 骨架与 v1 帧编解码"
```

---

### Task 2: 控制事件与 OPEN payload

**Files:**
- Create: `AdaCore/Sources/AdaProtocol/ControlEvents.swift`
- Create: `AdaCore/Sources/AdaProtocol/OpenPayload.swift`
- Create: `AdaCore/Tests/AdaProtocolTests/ControlEventsTests.swift`

**Interfaces:**
- Produces: `RegisterEvent`、`RegisteredEvent`、`AttachEvent`、`DetachEvent`、`ErrorEvent`、`OpenPayload`（`init(json:)`、`json()`、`ChannelType`）、`protoVersion = 1`、`AgentVersion`。

- [ ] **Step 1: 写失败测试**

`AdaCore/Tests/AdaProtocolTests/ControlEventsTests.swift`：

```swift
import XCTest
@testable import AdaProtocol

final class ControlEventsTests: XCTestCase {
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    func testRegisterEventWireFormat() throws {
        var ev = RegisterEvent(role: "agent", machineName: "mac-mini")
        ev.hostname = "mini.local"
        ev.os = "macos"
        ev.arch = "arm64"
        ev.agentVersion = "1.2.3"
        let obj = try JSONSerialization.jsonObject(with: encoder.encode(ev)) as! [String: Any]
        XCTAssertEqual(obj["type"] as? String, "register")
        XCTAssertEqual(obj["protoVersion"] as? Int, 1)
        XCTAssertEqual(obj["role"] as? String, "agent")
        XCTAssertEqual(obj["machineName"] as? String, "mac-mini")
        XCTAssertEqual(obj["hostname"] as? String, "mini.local")
        XCTAssertEqual(obj["os"] as? String, "macos")
        XCTAssertEqual(obj["arch"] as? String, "arm64")
        XCTAssertEqual(obj["agentVersion"] as? String, "1.2.3")
    }

    func testClientRegisterOmitsEmptyFields() throws {
        let ev = RegisterEvent(role: "client", machineName: "")
        let obj = try JSONSerialization.jsonObject(with: encoder.encode(ev)) as! [String: Any]
        XCTAssertNil(obj["machineName"])
        XCTAssertNil(obj["hostname"])
    }

    func testRegisteredAndAttachDecode() throws {
        let reg = try decoder.decode(RegisteredEvent.self, from: Data(
            #"{"type":"registered","protoVersion":1,"machineName":"web","attached":true}"#.utf8))
        XCTAssertEqual(reg.machineName, "web")
        XCTAssertTrue(reg.attached)
        let attach = try decoder.decode(AttachEvent.self, from: Data(
            #"{"type":"attach","client":"c1","channels":2}"#.utf8))
        XCTAssertEqual(attach.client, "c1")
        XCTAssertEqual(attach.channels, 2)
        let detach = try decoder.decode(DetachEvent.self, from: Data(#"{"type":"detach","client":"c1"}"#.utf8))
        XCTAssertEqual(detach.client, "c1")
        let err = try decoder.decode(ErrorEvent.self, from: Data(
            #"{"type":"error","code":"VERSION_MISMATCH","supported":[1]}"#.utf8))
        XCTAssertEqual(err.code, "VERSION_MISMATCH")
        XCTAssertEqual(err.supported, [1])
    }

    func testOpenPayloadExecAndForward() throws {
        let exec = try OpenPayload(json: Data(#"{"type":"exec","target":"web"}"#.utf8))
        XCTAssertEqual(exec.type, .exec)
        XCTAssertEqual(exec.target, "web")
        let fwd = try OpenPayload(json: Data(
            #"{"type":"tcp-forward","target":"web","dialAddr":"127.0.0.1:3000"}"#.utf8))
        XCTAssertEqual(fwd.type, .tcpForward)
        XCTAssertEqual(fwd.dialAddr, "127.0.0.1:3000")
    }

    func testOpenPayloadRejectsUnknownType() {
        XCTAssertThrowsError(try OpenPayload(json: Data(#"{"type":"pty"}"#.utf8)))
    }

    func testOpenPayloadEncodingKeepsTargetAndDialAddr() throws {
        let p = OpenPayload(type: .tcpForward, target: "web", dialAddr: "127.0.0.1:3000")
        let obj = try JSONSerialization.jsonObject(with: p.json()) as! [String: Any]
        XCTAssertEqual(obj["type"] as? String, "tcp-forward")
        XCTAssertEqual(obj["target"] as? String, "web")
        XCTAssertEqual(obj["dialAddr"] as? String, "127.0.0.1:3000")
    }
}
```

- [ ] **Step 2: 运行测试确认失败**

Run: `cd AdaCore && swift test --filter ControlEventsTests`
Expected: 编译失败（类型不存在）。

- [ ] **Step 3: 实现**

`AdaCore/Sources/AdaProtocol/ControlEvents.swift`：

```swift
import Foundation

public let protoVersion = 1
public enum AgentVersion { public static var value = "0.1.0" }

public struct RegisterEvent: Codable, Sendable {
    public var type = "register"
    public var protoVersion = 1
    public var role: String
    public var machineName: String?
    public var hostname: String?
    public var os: String?
    public var arch: String?
    public var agentVersion: String?

    public init(role: String, machineName: String) {
        self.role = role
        self.machineName = machineName.isEmpty ? nil : machineName
    }
}

public struct RegisteredEvent: Codable, Sendable {
    public var type: String
    public var protoVersion: Int
    public var machineName: String?
    public var attached: Bool
}

public struct AttachEvent: Codable, Sendable {
    public var type: String
    public var client: String
    public var channels: Int
}

public struct DetachEvent: Codable, Sendable {
    public var type: String
    public var client: String
}

public struct ErrorEvent: Codable, Sendable {
    public var type: String
    public var code: String
    public var supported: [Int]?
}
```

`AdaCore/Sources/AdaProtocol/OpenPayload.swift`：

```swift
import Foundation

public struct OpenPayload: Sendable {
    public enum ChannelType: String, Sendable {
        case exec
        case tcpForward = "tcp-forward"
    }

    public var type: ChannelType
    public var target: String?
    public var dialAddr: String?

    public init(type: ChannelType, target: String? = nil, dialAddr: String? = nil) {
        self.type = type
        self.target = target
        self.dialAddr = dialAddr
    }

    public init(json: Data) throws {
        guard let obj = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let rawType = obj["type"] as? String,
              let type = ChannelType(rawValue: rawType) else {
            throw ProtocolError.violation("未知通道类型")
        }
        self.type = type
        self.target = obj["target"] as? String
        self.dialAddr = obj["dialAddr"] as? String
    }

    public func json() throws -> Data {
        var obj: [String: Any] = ["type": type.rawValue]
        if let target { obj["target"] = target }
        if let dialAddr { obj["dialAddr"] = dialAddr }
        return try JSONSerialization.data(withJSONObject: obj)
    }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter ControlEventsTests`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaProtocol/ControlEvents.swift AdaCore/Sources/AdaProtocol/OpenPayload.swift \
  AdaCore/Tests/AdaProtocolTests/ControlEventsTests.swift
git commit -m "feat(adacore): 控制事件与 OPEN payload"
```

---

### Task 3: Session/Channel 多路复用与半关闭

**Files:**
- Create: `AdaCore/Sources/AdaProtocol/Transport.swift`
- Create: `AdaCore/Sources/AdaProtocol/SerialSender.swift`
- Create: `AdaCore/Sources/AdaProtocol/Channel.swift`
- Create: `AdaCore/Sources/AdaProtocol/Session.swift`
- Replace: `AdaCore/Tests/TestSupport/Placeholder.swift` → `AdaCore/Tests/TestSupport/PipeTransport.swift`
- Create: `AdaCore/Tests/AdaProtocolTests/SessionTests.swift`

**Interfaces:**
- Produces: `Transport`、`TransportError`、`SerialSender`、`Channel`、`Session`、`SessionError`、`SessionEventResult`。

- [ ] **Step 1: 写共享测试传输**

`AdaCore/Tests/TestSupport/PipeTransport.swift`：

```swift
import Foundation
import AdaProtocol

public actor PipeTransport: Transport {
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false
    private weak var peer: PipeTransport?

    public init() {}

    public static func pair() async -> (PipeTransport, PipeTransport) {
        let a = PipeTransport(), b = PipeTransport()
        await a.setPeer(b)
        await b.setPeer(a)
        return (a, b)
    }

    private func setPeer(_ p: PipeTransport) { peer = p }

    public func send(_ data: Data) async throws {
        guard !closed, let peer else { throw TransportError.closed }
        await peer.enqueue(data)
    }

    private func enqueue(_ data: Data) {
        guard !closed else { return }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            queue.append(data)
        }
    }

    public func receive() async throws -> Data {
        if !queue.isEmpty { return queue.removeFirst() }
        if closed { throw TransportError.closed }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        queue.removeAll()
        waiter?.resume(throwing: TransportError.closed)
        waiter = nil
        await peer?.closeFromPeer()
    }

    private func closeFromPeer() {
        guard !closed else { return }
        closed = true
        queue.removeAll()
        waiter?.resume(throwing: TransportError.closed)
        waiter = nil
    }
}
```

- [ ] **Step 2: 写失败测试**

`AdaCore/Tests/AdaProtocolTests/SessionTests.swift`：

```swift
import XCTest
@testable import AdaProtocol
import TestSupport

final class SessionTests: XCTestCase {
    func testOpenAndRouteData() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let accepted = expectation(description: "accepted")
        let initiator = Session(transport: ta, role: .initiator, handler: nil)
        let acceptor = Session(transport: tb, role: .acceptor) { ch, open in
            XCTAssertEqual(open, Data(#"{"type":"exec"}"#.utf8))
            Task {
                try await ch.write(Data("pong".utf8))
                await ch.close()
            }
            accepted.fulfill()
        }
        let ch = try await initiator.openChannel(Data(#"{"type":"exec"}"#.utf8))
        await fulfillment(of: [accepted], timeout: 2)

        var got = Data()
        while let chunk = try await ch.read() { got.append(chunk) }
        XCTAssertEqual(got, Data("pong".utf8))
        await initiator.close()
        await acceptor.close()
    }

    func testCloseReasonSurfaces() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let initiator = Session(transport: ta, role: .initiator, handler: nil)
        let acceptor = Session(transport: tb, role: .acceptor) { ch, _ in
            await ch.close(reason: .unknownMachine)
        }
        let ch = try await initiator.openChannel(Data())
        do {
            while let _ = try await ch.read() {}
            XCTFail("应抛 CloseError")
        } catch let e as CloseError {
            XCTAssertEqual(e.reason, .unknownMachine)
        }
        await initiator.close()
        await acceptor.close()
    }

    func testPingPongAndEvent() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let a = Session(transport: ta, role: .initiator, handler: nil)
        let b = Session(transport: tb, role: .acceptor, handler: nil)
        try await b.ping(timeout: .seconds(1))
        try await a.sendEvent(Data(#"{"type":"attach","client":"c1","channels":1}"#.utf8))
        switch await b.nextEvent(timeout: .seconds(1)) {
        case .event(let d): XCTAssertTrue(String(decoding: d, as: UTF8.self).contains("attach"))
        default: XCTFail("未收到事件")
        }
        await a.close(); await b.close()
    }

    func testPingTimeout() async throws {
        let (ta, _) = await PipeTransport.pair()
        let a = Session(transport: ta, role: .initiator, handler: nil)
        do {
            try await a.ping(timeout: .milliseconds(100))
            XCTFail("应超时")
        } catch SessionError.pingTimeout {
        }
        await a.close()
    }
}
```

- [ ] **Step 3: 运行测试确认失败**

Run: `cd AdaCore && swift test --filter SessionTests`
Expected: 编译失败。

- [ ] **Step 4: 最小实现**

`AdaCore/Sources/AdaProtocol/Transport.swift`：

```swift
import Foundation

public protocol Transport: AnyObject {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func close() async
}

public enum TransportError: Error, Equatable {
    case closed
    case unexpectedText(String)
}
```

`AdaCore/Sources/AdaProtocol/SerialSender.swift`：

```swift
import Foundation

actor SerialSender {
    private struct Pending {
        let data: Data
        let continuation: CheckedContinuation<Void, Error>
    }

    private let transport: Transport
    private var queue: [Pending] = []
    private var draining = false
    private var failure: Error?

    init(_ transport: Transport) { self.transport = transport }

    func send(_ data: Data) async throws {
        if let failure { throw failure }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.append(Pending(data: data, continuation: cont))
            if !draining {
                draining = true
                Task { await self.drain() }
            }
        }
    }

    private func drain() async {
        while !queue.isEmpty {
            let item = queue.removeFirst()
            if let failure {
                item.continuation.resume(throwing: failure)
                continue
            }
            do {
                try await transport.send(item.data)
                item.continuation.resume()
            } catch {
                failure = error
                item.continuation.resume(throwing: error)
                for pending in queue {
                    pending.continuation.resume(throwing: error)
                }
                queue.removeAll()
            }
        }
        draining = false
    }
}
```

`AdaCore/Sources/AdaProtocol/Session.swift`：

```swift
import Foundation

public enum SessionError: Error, Equatable {
    case notInitiator
    case idExhausted
    case closed
    case pingTimeout
}

public enum SessionEventResult: Sendable {
    case event(Data)
    case timeout
    case closed
}

public actor Session {
    public enum Role: Sendable { case initiator, acceptor }
    public typealias Handler = @Sendable (Channel, Data) async throws -> Void

    private let transport: Transport
    private let role: Role
    private let handler: Handler?
    private let sender: SerialSender

    private var channels: [UInt32: Channel] = [:]
    private var nextID: UInt32 = 0
    private var closed = false
    private var failure: Error?
    private var pendingEvents: [Data] = []
    private var eventWaiter: CheckedContinuation<SessionEventResult, Never>?
    private var pingWaiter: CheckedContinuation<Void, Error>?
    private var closeWaiter: CheckedContinuation<Void, Never>?

    public init(transport: Transport, role: Role, handler: Handler?) {
        self.transport = transport
        self.role = role
        self.handler = handler
        self.sender = SerialSender(transport)
        Task { [weak self] in await self?.readLoop() }
    }

    public func openChannel(_ payload: Data) async throws -> Channel {
        guard role == .initiator else { throw SessionError.notInitiator }
        guard nextID < UInt32.max / 2 - 1 else { throw SessionError.idExhausted }
        nextID += 1
        let id = nextID
        let ch = Channel(id: id, session: self)
        channels[id] = ch
        do {
            try await sender.send(Frame(kind: .open, channel: id, payload: payload).encode())
        } catch {
            channels.removeValue(forKey: id)
            throw error
        }
        return ch
    }

    public func sendEvent(_ payload: Data) async throws {
        try await sender.send(Frame(kind: .event, payload: payload).encode())
    }

    public func nextEvent(timeout: Duration) async -> SessionEventResult {
        if !pendingEvents.isEmpty { return .event(pendingEvents.removeFirst()) }
        if closed { return .closed }
        return await withCheckedContinuation { (cont: CheckedContinuation<SessionEventResult, Never>) in
            eventWaiter = cont
            Task { try? await Task.sleep(for: timeout); await self.eventTimeout() }
        }
    }

    public func ping(timeout: Duration) async throws {
        if closed { throw failure ?? SessionError.closed }
        let nonce = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pingWaiter = cont
            Task {
                do { try await self.sender.send(Frame(kind: .ping, payload: nonce).encode()) }
                catch { await self.failPing(error) }
            }
            Task { try? await Task.sleep(for: timeout); await self.pingTimeout() }
        }
    }

    public func waitClosed() async {
        if closed { return }
        await withCheckedContinuation { closeWaiter = $0 }
    }

    public func close() async { await finish(error: nil) }

    func sendFrame(_ frame: Frame) async throws {
        guard frame.payload.count <= maxPayload else { throw ProtocolError.tooLarge }
        try await sender.send(frame.encode())
    }

    func removeChannelIfBothClosed(_ id: UInt32) {
        channels.removeValue(forKey: id)
    }

    private func readLoop() async {
        while true {
            let data: Data
            do { data = try await transport.receive() }
            catch { await finish(error: error); return }
            let frame: Frame
            do { frame = try Frame.decode(data) }
            catch { await finish(error: error); return }
            do { try await route(frame) }
            catch { await finish(error: error); return }
        }
    }

    private func route(_ frame: Frame) async throws {
        switch frame.kind {
        case .open:
            guard role == .acceptor, frame.channel != 0 else {
                throw ProtocolError.violation("OPEN 角色/通道非法")
            }
            guard channels[frame.channel] == nil else {
                throw ProtocolError.violation("重复通道 ID")
            }
            let ch = Channel(id: frame.channel, session: self)
            channels[frame.channel] = ch
            if let handler {
                Task {
                    do { try await handler(ch, frame.payload) }
                    catch {
                        await ch.close(reason: .rejected)
                        _ = await ch.closeRecv(reason: .rejected)
                        await self.removeChannelIfBothClosed(frame.channel)
                    }
                }
            } else {
                await ch.close(reason: .rejected)
                _ = await ch.closeRecv(reason: .rejected)
                await removeChannelIfBothClosed(frame.channel)
            }
        case .data:
            guard frame.channel != 0 else {
                throw ProtocolError.violation("控制通道 DATA")
            }
            if let ch = channels[frame.channel] { try await ch.deliver(frame.payload) }
        case .window:
            guard frame.payload.count == 4 else {
                throw ProtocolError.violation("WINDOW 长度")
            }
            let n = UInt32(frame.payload[frame.payload.startIndex]) << 24
                | UInt32(frame.payload[frame.payload.startIndex + 1]) << 16
                | UInt32(frame.payload[frame.payload.startIndex + 2]) << 8
                | UInt32(frame.payload[frame.payload.startIndex + 3])
            if let ch = channels[frame.channel] { await ch.addCredit(Int(n)) }
        case .close:
            guard frame.payload.count == 2 else {
                throw ProtocolError.violation("CLOSE 长度")
            }
            if let ch = channels[frame.channel] {
                if await ch.closeRecv(reason: closeReason(from: frame.payload)) {
                    removeChannelIfBothClosed(frame.channel)
                }
            }
        case .ping:
            guard frame.channel == 0 else {
                throw ProtocolError.violation("PING 非控制通道")
            }
            try await sender.send(Frame(kind: .pong, payload: frame.payload).encode())
        case .pong:
            if frame.channel == 0 {
                pingWaiter?.resume()
                pingWaiter = nil
            }
        case .event:
            guard frame.channel == 0 else {
                throw ProtocolError.violation("EVENT 非控制通道")
            }
            if let waiter = eventWaiter {
                eventWaiter = nil
                waiter.resume(returning: .event(frame.payload))
            } else {
                pendingEvents.append(frame.payload)
            }
        }
    }

    private func eventTimeout() {
        guard let waiter = eventWaiter else { return }
        eventWaiter = nil
        waiter.resume(returning: .timeout)
    }

    private func pingTimeout() {
        guard let waiter = pingWaiter else { return }
        pingWaiter = nil
        waiter.resume(throwing: SessionError.pingTimeout)
    }

    private func failPing(_ error: Error) {
        guard let waiter = pingWaiter else { return }
        pingWaiter = nil
        waiter.resume(throwing: error)
    }

    private func finish(error: Error?) async {
        guard !closed else { return }
        closed = true
        failure = error
        let all = Array(channels.values)
        channels.removeAll()
        for ch in all { await ch.kill() }
        eventWaiter?.resume(returning: .closed)
        eventWaiter = nil
        pingWaiter?.resume(throwing: error ?? SessionError.closed)
        pingWaiter = nil
        closeWaiter?.resume()
        closeWaiter = nil
        await transport.close()
    }
}
```

`AdaCore/Sources/AdaProtocol/Channel.swift`（Task 4 会把它扩展为多等待者 + 写闸门）：

```swift
import Foundation

public enum ChannelError: Error, Equatable {
    case closedPipe
    case sessionClosed
}

public actor Channel {
    public nonisolated let id: UInt32
    private unowned let session: Session

    private var sendCredit = initialWindow
    private var recvCredit = initialWindow
    private var buffer = Data()
    private var readEOF = false
    private var recvReason: CloseReason = .normal
    private var sentClose = false
    private var dead = false
    private var readWaiter: CheckedContinuation<Void, Error>?
    private var creditWaiter: CheckedContinuation<Void, Error>?

    init(id: UInt32, session: Session) {
        self.id = id
        self.session = session
    }

    public func write(_ data: Data) async throws {
        var offset = 0
        while offset < data.count {
            let n = try await reserveCredit(want: data.count - offset)
            let chunk = data.subdata(in: offset..<(offset + n))
            try await session.sendFrame(Frame(kind: .data, channel: id, payload: chunk))
            offset += n
        }
    }

    public func read(max: Int = 65_536) async throws -> Data? {
        while true {
            if !buffer.isEmpty {
                let n = min(max, buffer.count)
                let chunk = buffer.prefix(n)
                buffer.removeFirst(n)
                recvCredit += n
                let win = Data([
                    UInt8((n >> 24) & 0xff), UInt8((n >> 16) & 0xff),
                    UInt8((n >> 8) & 0xff), UInt8(n & 0xff),
                ])
                try? await session.sendFrame(Frame(kind: .window, channel: id, payload: win))
                return Data(chunk)
            }
            if readEOF {
                if recvReason != .normal { throw CloseError(recvReason) }
                return nil
            }
            if dead { throw ChannelError.sessionClosed }
            try await withCheckedThrowingContinuation { readWaiter = $0 }
        }
    }

    public func close(reason: CloseReason = .normal) async {
        if sentClose { return }
        sentClose = true
        creditWaiter?.resume(throwing: ChannelError.closedPipe)
        creditWaiter = nil
        try? await session.sendFrame(Frame(kind: .close, channel: id, payload: closeReasonData(reason)))
        if readEOF { await session.removeChannelIfBothClosed(id) }
    }

    private func reserveCredit(want: Int) async throws -> Int {
        while true {
            if dead { throw ChannelError.sessionClosed }
            if sentClose { throw ChannelError.closedPipe }
            if sendCredit > 0 {
                let n = min(want, sendCredit, maxPayload)
                sendCredit -= n
                return n
            }
            try await withCheckedThrowingContinuation { creditWaiter = $0 }
        }
    }

    func deliver(_ data: Data) async throws {
        if readEOF { return }
        guard recvCredit >= data.count else {
            throw ProtocolError.violation("流控超收")
        }
        recvCredit -= data.count
        buffer.append(data)
        readWaiter?.resume()
        readWaiter = nil
    }

    func closeRecv(reason: CloseReason) -> Bool {
        readEOF = true
        recvReason = reason
        readWaiter?.resume()
        readWaiter = nil
        return sentClose
    }

    func addCredit(_ n: Int) {
        sendCredit += n
        creditWaiter?.resume()
        creditWaiter = nil
    }

    func kill() {
        dead = true
        creditWaiter?.resume(throwing: ChannelError.sessionClosed)
        creditWaiter = nil
        readWaiter?.resume(throwing: ChannelError.sessionClosed)
        readWaiter = nil
    }
}
```

- [ ] **Step 5: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter SessionTests`
Expected: PASS（4 tests）。

- [ ] **Step 6: 提交**

```bash
git add AdaCore/Sources/AdaProtocol/Transport.swift AdaCore/Sources/AdaProtocol/SerialSender.swift \
  AdaCore/Sources/AdaProtocol/Channel.swift AdaCore/Sources/AdaProtocol/Session.swift \
  AdaCore/Tests/TestSupport/PipeTransport.swift AdaCore/Tests/AdaProtocolTests/SessionTests.swift
git commit -m "feat(adacore): 会话多路复用与通道半关闭"
```

---

### Task 4: 流控与写序列化

**Files:**
- Modify: `AdaCore/Sources/AdaProtocol/Channel.swift`
- Create: `AdaCore/Tests/AdaProtocolTests/FlowControlTests.swift`

**Interfaces:**
- Produces: 256 KiB 初始信用、WINDOW 归还、超收即协议错误、写调用整体串行化、半关闭下通道保留至双向关闭。

- [ ] **Step 1: 写失败测试**

`AdaCore/Tests/AdaProtocolTests/FlowControlTests.swift`：

```swift
import XCTest
@testable import AdaProtocol
import TestSupport

final class FlowControlTests: XCTestCase {
    func testWriterBlocksAtInitialWindowUntilWindowReturned() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let reader = Session(transport: tb, role: .acceptor) { ch, _ in
            try? await Task.sleep(for: .milliseconds(100))
            var total = 0
            while total < initialWindow + 1024, let chunk = try? await ch.read() {
                guard let chunk else { break }
                total += chunk.count
            }
            await ch.close()
        }
        let writer = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await writer.openChannel(Data())
        let payload = Data(repeating: 0x42, count: initialWindow + 1024)
        let start = ContinuousClock.now
        try await ch.write(payload)
        XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(80))
        await writer.close(); await reader.close()
    }

    func testOverrunKillsSession() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let receiver = Session(transport: tb, role: .acceptor) { _, _ in }
        let sender = Session(transport: ta, role: .initiator, handler: nil)
        _ = try await sender.openChannel(Data())
        let big = Data(repeating: 0x41, count: maxPayload)
        for _ in 0..<9 {
            try await ta.send(Frame(kind: .data, channel: 1, payload: big).encode())
        }
        await receiver.waitClosed()
    }

    func testPeerCloseThenWindowReturnedIsNotDropped() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let peerClosed = expectation(description: "peer closed")
        let peer = Session(transport: tb, role: .acceptor) { ch, _ in
            var total = 0
            while total < initialWindow + 64 * 1024, let chunk = try? await ch.read() {
                guard let chunk else { break }
                total += chunk.count
            }
            await ch.close()
            peerClosed.fulfill()
        }
        let writer = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await writer.openChannel(Data())
        try await ch.write(Data(repeating: 0x43, count: initialWindow + 64 * 1024))
        await fulfillment(of: [peerClosed], timeout: 3)
        var drained = 0
        while let chunk = try await ch.read() { drained += chunk.count }
        XCTAssertEqual(drained, 0)
        await writer.close(); await peer.close()
    }
}
```

- [ ] **Step 2: 运行测试确认失败**

Run: `cd AdaCore && swift test --filter FlowControlTests`
Expected: 挂起或失败（单 waiter 在并发/多次唤醒时丢失）。

- [ ] **Step 3: 修改 Channel**

把单个 `readWaiter`/`creditWaiter` 改为数组，并加写闸门：

```swift
private var readWaiters: [CheckedContinuation<Void, Error>] = []
private var creditWaiters: [CheckedContinuation<Void, Error>] = []
private var writing = false
private var writeWaiters: [CheckedContinuation<Void, Error>] = []

public func write(_ data: Data) async throws {
    try await acquireWrite()
    defer { releaseWrite() }
    var offset = 0
    while offset < data.count {
        let n = try await reserveCredit(want: data.count - offset)
        let chunk = data.subdata(in: offset..<(offset + n))
        try await session.sendFrame(Frame(kind: .data, channel: id, payload: chunk))
        offset += n
    }
}

private func acquireWrite() async throws {
    while writing {
        try await withCheckedThrowingContinuation { writeWaiters.append($0) }
    }
    writing = true
}

private func releaseWrite() {
    writing = false
    if !writeWaiters.isEmpty {
        writeWaiters.removeFirst().resume()
    }
}

private func wakeRead(_ error: Error? = nil) {
    while !readWaiters.isEmpty {
        let w = readWaiters.removeFirst()
        if let error { w.resume(throwing: error) } else { w.resume() }
    }
}

private func wakeCredit(_ error: Error? = nil) {
    while !creditWaiters.isEmpty {
        let w = creditWaiters.removeFirst()
        if let error { w.resume(throwing: error) } else { w.resume() }
    }
}
```

- `read()` 等待改为 `readWaiters.append($0)`；
- `reserveCredit()` 等待改为 `creditWaiters.append($0)`；
- `deliver()`/`closeRecv()` 调 `wakeRead()`；`addCredit()` 调 `wakeCredit()`；
- `close(reason:)` 与 `kill()` 调 `wakeCredit(throwing:)`/`wakeRead(throwing:)`，并唤醒 `writeWaiters`（`closedPipe`/`sessionClosed`）；`releaseWrite()` 只唤醒一个写者。

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter FlowControlTests`
Expected: PASS（3 tests）。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaProtocol/Channel.swift AdaCore/Tests/AdaProtocolTests/FlowControlTests.swift
git commit -m "feat(adacore): 流控信用与写序列化"
```

---

### Task 5: 传输层（WSS）+ 注册握手 + 退避/心跳

**Files:**
- Create: `AdaCore/Sources/AdaTransport/WSTransport.swift`
- Create: `AdaCore/Sources/AdaTransport/Handshake.swift`
- Create: `AdaCore/Sources/AdaTransport/Backoff.swift`
- Create: `AdaCore/Sources/AdaTransport/Keepalive.swift`
- Create: `AdaCore/Tests/AdaTransportTests/BackoffTests.swift`
- Create: `AdaCore/Tests/AdaTransportTests/HandshakeTests.swift`

**Interfaces:**
- Produces: `WSTransport`、`Handshake.connectAndRegister(...)`、`HandshakeError`、`Backoff`、`Keepalive.loop(...)`。

- [ ] **Step 1: 写失败测试**

`BackoffTests.swift`：

```swift
import XCTest
@testable import AdaTransport

final class BackoffTests: XCTestCase {
    func testDoublesAndCaps() {
        var b = Backoff(base: .seconds(1), max: .seconds(5), jitter: 0)
        XCTAssertEqual(b.next(), .seconds(1))
        XCTAssertEqual(b.next(), .seconds(2))
        XCTAssertEqual(b.next(), .seconds(4))
        XCTAssertEqual(b.next(), .seconds(5))
        XCTAssertEqual(b.next(), .seconds(5))
        b.reset()
        XCTAssertEqual(b.next(), .seconds(1))
    }
}
```

`HandshakeTests.swift`：

```swift
import XCTest
@testable import AdaProtocol
@testable import AdaTransport
import TestSupport

final class HandshakeTests: XCTestCase {
    func testRegistersAndReturnsEvent() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = Session(transport: relayTr, role: .initiator, handler: nil)
        Task {
            switch await relay.nextEvent(timeout: .seconds(2)) {
            case .event(let data):
                let reg = try! JSONDecoder().decode(RegisterEvent.self, from: data)
                XCTAssertEqual(reg.role, "agent")
                XCTAssertEqual(reg.machineName, "mac-mini")
                try! await relay.sendEvent(Data(
                    #"{"type":"registered","protoVersion":1,"machineName":"mac-mini","attached":false}"#.utf8))
            default: XCTFail("未收到 register")
            }
        }
        let (session, reg) = try await Handshake.connectAndRegister(
            baseURL: URL(string: "https://relay.test")!,
            endpoint: "agent", token: "tok", role: "agent",
            machineName: "mac-mini", handler: nil,
            dialer: { _, _ in clientTr },
            statusProbe: { _, _ in nil },
            timeout: .seconds(2))
        XCTAssertEqual(reg.machineName, "mac-mini")
        await session.close(); await relay.close()
    }

    func testAuthFailureIsFatal() async {
        do {
            _ = try await Handshake.connectAndRegister(
                baseURL: URL(string: "https://relay.test")!, endpoint: "agent",
                token: "bad", role: "agent", machineName: "m", handler: nil,
                dialer: { _, _ in throw TransportError.closed },
                statusProbe: { _, _ in 401 },
                timeout: .seconds(1))
            XCTFail("应抛致命错误")
        } catch HandshakeError.unauthorized(let status) {
            XCTAssertEqual(status, 401)
        } catch {
            XCTFail("错误类型: \(error)")
        }
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd AdaCore && swift test --filter BackoffTests` / `swift test --filter HandshakeTests`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`Backoff.swift`：

```swift
import Foundation

public struct Backoff: Sendable {
    private let base: Duration
    private let max: Duration
    private let jitter: Double
    private var current: Duration = .zero

    public init(base: Duration, max: Duration, jitter: Double) {
        self.base = base
        self.max = max
        self.jitter = jitter
    }

    public mutating func next() -> Duration {
        if current == .zero { current = base }
        else if current < max { current = current * 2 }
        if current > max { current = max }
        guard jitter > 0 else { return current }
        let factor = 1.0 + (Double.random(in: -1...1) * jitter)
        return .seconds(seconds(current) * factor)
    }

    public mutating func reset() { current = .zero }

    private func seconds(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}
```

`WSTransport.swift`：

```swift
import Foundation
import AdaProtocol

public final class WSTransport: Transport, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var closed = false

    public init(url: URL, headers: [String: String] = [:]) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        task = session.webSocketTask(with: request)
        task.resume()
    }

    public func send(_ data: Data) async throws { try await task.send(.data(data)) }

    public func receive() async throws -> Data {
        let message = try await task.receive()
        switch message {
        case .data(let data): return data
        case .string(let text): throw TransportError.unexpectedText(text)
        @unknown default: throw TransportError.unexpectedText("unknown message")
        }
    }

    public func close() async {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        lock.unlock()
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    public static func probeHTTPStatus(url: URL, headers: [String: String]) async -> Int? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }
}
```

`Handshake.swift`：

```swift
import Foundation
import AdaProtocol

public enum HandshakeError: Error, Equatable {
    case unauthorized(Int)
    case versionMismatch
    case machineMismatch
    case registerTimeout
    case closed
    case protocolError(String)
}

public enum Handshake {
    public typealias Dialer = @Sendable (URL, [String: String]) async throws -> Transport
    public typealias StatusProbe = @Sendable (URL, [String: String]) async -> Int?

    public static func connectAndRegister(
        baseURL: URL, endpoint: String, token: String, role: String,
        machineName: String, handler: Session.Handler?,
        dialer: Dialer? = nil, statusProbe: StatusProbe? = nil,
        timeout: Duration = .seconds(10)
    ) async throws -> (Session, RegisteredEvent) {
        let url = endpointURL(baseURL, endpoint)
        let headers = ["Authorization": "Bearer \(token)"]
        let transport: Transport
        do {
            transport = try await (dialer ?? { url, headers in
                WSTransport(url: url, headers: headers)
            })(url, headers)
        } catch {
            let status = await (statusProbe ?? WSTransport.probeHTTPStatus)(url, headers)
            if status == 401 || status == 403 { throw HandshakeError.unauthorized(status!) }
            throw error
        }
        let session = Session(transport: transport, role: .acceptor, handler: handler)
        var reg = RegisterEvent(role: role, machineName: machineName)
        reg.hostname = ProcessInfo.processInfo.hostName
        if role == "agent" {
            reg.os = "macos"
            reg.arch = currentArch()
            reg.agentVersion = AgentVersion.value
        }
        try await session.sendEvent(try JSONEncoder().encode(reg))

        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            switch await session.nextEvent(timeout: deadline - ContinuousClock.now) {
            case .event(let data):
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                switch object?["type"] as? String {
                case "registered":
                    return (session, try JSONDecoder().decode(RegisteredEvent.self, from: data))
                case "error":
                    let ev = try JSONDecoder().decode(ErrorEvent.self, from: data)
                    await session.close()
                    switch ev.code {
                    case "VERSION_MISMATCH": throw HandshakeError.versionMismatch
                    case "MACHINE_MISMATCH": throw HandshakeError.machineMismatch
                    default: throw HandshakeError.protocolError(ev.code)
                    }
                default: continue
                }
            case .timeout:
                await session.close()
                throw HandshakeError.registerTimeout
            case .closed:
                await session.close()
                let status = await (statusProbe ?? WSTransport.probeHTTPStatus)(url, headers)
                if status == 401 || status == 403 { throw HandshakeError.unauthorized(status!) }
                throw HandshakeError.closed
            }
        }
        await session.close()
        throw HandshakeError.registerTimeout
    }

    public static func endpointURL(_ base: URL, _ endpoint: String) -> URL {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.scheme = (components.scheme == "https") ? "wss" : "ws"
        var path = components.path
        if path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/" + endpoint
        return components.url!
    }
}

func currentArch() -> String {
    #if arch(arm64)
    return "arm64"
    #else
    return "x86_64"
    #endif
}
```

`Keepalive.swift`：

```swift
import Foundation
import AdaProtocol

public enum Keepalive {
    public static func loop(session: Session, interval: Duration, timeout: Duration) async -> Error? {
        while true {
            do { try await session.ping(timeout: timeout) }
            catch { return error }
            do { try await Task.sleep(for: interval) }
            catch { return error }
        }
    }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter BackoffTests && swift test --filter HandshakeTests`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaTransport AdaCore/Tests/AdaTransportTests
git commit -m "feat(adacore): wss 传输、注册握手与心跳退避"
```

---

### Task 6: MCP NDJSON 框架与 JSON-RPC 分发

**Files:**
- Create: `AdaCore/Sources/AdaAgent/MCP/NDJSON.swift`
- Create: `AdaCore/Sources/AdaAgent/MCP/RPC.swift`
- Create: `AdaCore/Sources/AdaAgent/MCP/ToolRegistry.swift`
- Create: `AdaCore/Sources/AdaAgent/MCP/MCPServer.swift`
- Create: `AdaCore/Tests/AdaAgentTests/MCPServerTests.swift`

**Interfaces:**
- Produces: `maxLineBytes`、`NDJSONWriter`、`NDJSONReader`、`RPCError`、`RPCRequest`、`Tool`、`ToolContext`、`ToolRegistry`（不含 `default`）、`MCPServer.serve()`。

- [ ] **Step 1: 写失败测试**

`MCPServerTests.swift`（用 `TestSupport.PipeTransport` 建一对会话，客户端通道写 NDJSON 并逐行读）：

```swift
import XCTest
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

final class MCPServerTests: XCTestCase {
    private func start(_ registry: ToolRegistry) async throws -> (Session, Channel) {
        let (ta, tb) = await PipeTransport.pair()
        let server = Session(transport: tb, role: .acceptor) { ch, _ in
            Task { await MCPServer(channel: ch, registry: registry).serve() }
        }
        let client = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await client.openChannel(Data(#"{"type":"exec"}"#.utf8))
        _ = server
        return (client, ch)
    }

    private func readLine(_ ch: Channel) async throws -> [String: Any] {
        var buf = Data()
        while true {
            guard let chunk = try await ch.read() else { throw ChannelError.closedPipe }
            buf.append(chunk)
            if let idx = buf.firstIndex(of: 0x0a) {
                return try JSONSerialization.jsonObject(with: Data(buf[..<idx])) as! [String: Any]
            }
        }
    }

    private func send(_ ch: Channel, _ json: String) async throws {
        try await ch.write(Data(json.utf8) + Data([0x0a]))
    }

    func testInitializePingListAndErrors() async throws {
        var registry = ToolRegistry()
        registry.register(Tool(name: "dummy", description: "d", schemaJSON: #"{"type":"object"}"#) { _, _ in
            ["ok": true]
        })
        let (client, ch) = try await start(registry)

        try await send(ch, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        let result = try await readLine(ch)["result"] as! [String: Any]
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "ada-agent")

        try await send(ch, #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        XCTAssertNotNil(try await readLine(ch)["result"])

        try await send(ch, #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#)
        let tools = (try await readLine(ch)["result"] as! [String: Any])["tools"] as! [[String: Any]]
        XCTAssertEqual(tools.first?["name"] as? String, "dummy")

        try await send(ch, "not-json")
        XCTAssertEqual(((try await readLine(ch)["error"] as? [String: Any])?["code"]) as? Int, -32700)

        try await send(ch, #"{"jsonrpc":"2.0","id":4,"method":"nope"}"#)
        XCTAssertEqual(((try await readLine(ch)["error"] as? [String: Any])?["code"]) as? Int, -32601)

        try await send(ch, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"nope","arguments":{}}}"#)
        XCTAssertEqual(((try await readLine(ch)["error"] as? [String: Any])?["code"]) as? Int, -32602)

        await client.close()
    }

    func testCancellationCancelsInFlightTool() async throws {
        let started = expectation(description: "started")
        let cancelled = expectation(description: "cancelled")
        var registry = ToolRegistry()
        registry.register(Tool(name: "block", description: "b", schemaJSON: #"{"type":"object"}"#) { _, _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancelled.fulfill(); throw CancellationError() }
            return [:]
        })
        let (client, ch) = try await start(registry)
        try await send(ch, #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"block","arguments":{}}}"#)
        await fulfillment(of: [started], timeout: 2)
        try await send(ch, #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":9}}"#)
        await fulfillment(of: [cancelled], timeout: 2)
        let err = try await readLine(ch)
        XCTAssertEqual(((err["error"] as? [String: Any])?["code"]) as? Int, -32001)
        await client.close()
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd AdaCore && swift test --filter MCPServerTests`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`NDJSON.swift`：

```swift
import Foundation
import AdaProtocol

public let maxLineBytes = 64 << 20

public actor NDJSONWriter {
    private let channel: Channel
    public init(channel: Channel) { self.channel = channel }

    public func sendObject(_ object: [String: Any]) async {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        if data.count + 1 > maxLineBytes {
            let fallback: [String: Any] = [
                "jsonrpc": "2.0",
                "id": object["id"] ?? NSNull(),
                "error": ["code": -32603, "message": "响应超过单行上限，请缩小查询范围"],
            ]
            guard var fb = try? JSONSerialization.data(withJSONObject: fallback) else { return }
            fb.append(0x0a)
            try? await channel.write(fb)
            return
        }
        data.append(0x0a)
        try? await channel.write(data)
    }

    public func notification(method: String, data: Data) async {
        await sendObject([
            "jsonrpc": "2.0",
            "method": method,
            "params": ["data": data.base64EncodedString()],
        ])
    }
}

public struct NDJSONReader {
    private let channel: Channel
    private var buffer = Data()
    public init(channel: Channel) { self.channel = channel }

    public mutating func readLine() async throws -> Data? {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return line
            }
            if buffer.count > maxLineBytes { return nil }
            guard let chunk = try await channel.read() else {
                return buffer.isEmpty ? nil : buffer
            }
            buffer.append(chunk)
        }
    }
}
```

`RPC.swift`：

```swift
import Foundation

public struct RPCError: Error, Equatable {
    public let code: Int
    public let message: String
    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

public struct RPCRequest {
    public let id: Any?
    public let method: String
    public let params: [String: Any]?
    public var isNotification: Bool { id == nil }
    public var idKey: String { "\(id ?? "null")" }
    public init(id: Any?, method: String, params: [String: Any]?) {
        self.id = id
        self.method = method
        self.params = params
    }
}
```

`ToolRegistry.swift`：

```swift
import Foundation
import AdaProtocol

public struct Tool {
    public let name: String
    public let description: String
    public let schemaJSON: String
    public let run: (Data, ToolContext) async throws -> [String: Any]

    public init(name: String, description: String, schemaJSON: String,
                run: @escaping (Data, ToolContext) async throws -> [String: Any]) {
        self.name = name
        self.description = description
        self.schemaJSON = schemaJSON
        self.run = run
    }
}

public final class ToolContext: @unchecked Sendable {
    public let channel: Channel
    public let notifications: NDJSONWriter
    public init(channel: Channel, notifications: NDJSONWriter) {
        self.channel = channel
        self.notifications = notifications
    }
}

public struct ToolRegistry {
    private var tools: [String: Tool] = [:]
    private var order: [String] = []

    public init() {}

    public mutating func register(_ tool: Tool) {
        if tools[tool.name] == nil { order.append(tool.name) }
        tools[tool.name] = tool
    }

    public func tool(named name: String) -> Tool? { tools[name] }
    public var list: [Tool] { order.compactMap { tools[$0] } }
    public var names: [String] { order }
}
```

`MCPServer.swift`：

```swift
import Foundation
import AdaProtocol

public actor MCPServer {
    private let channel: Channel
    private let registry: ToolRegistry
    private let writer: NDJSONWriter
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var waiter: CheckedContinuation<RPCRequest?, Never>?

    public init(channel: Channel, registry: ToolRegistry) {
        self.channel = channel
        self.registry = registry
        self.writer = NDJSONWriter(channel: channel)
    }

    public func serve() async {
        var reader = NDJSONReader(channel: channel)
        var requests: [RPCRequest] = []
        let worker = Task {
            while true {
                let req: RPCRequest?
                if !requests.isEmpty {
                    req = requests.removeFirst()
                } else {
                    req = await withCheckedContinuation { self.waiter = $0 }
                }
                guard let req else { return }
                await self.handle(req)
            }
        }

        while true {
            guard let line = try? await reader.readLine(), let line else { break }
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["jsonrpc"] as? String == "2.0",
                  let method = object["method"] as? String else {
                await writer.sendObject(["jsonrpc": "2.0", "id": NSNull(),
                                         "error": ["code": -32700, "message": "解析失败"]])
                continue
            }
            let req = RPCRequest(id: object["id"], method: method,
                                 params: object["params"] as? [String: Any])
            if req.isNotification {
                await handleNotification(req)
                continue
            }
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: req)
            } else {
                requests.append(req)
            }
        }

        if let waiter {
            self.waiter = nil
            waiter.resume(returning: nil)
        }
        await worker.value
    }

    private func handle(_ req: RPCRequest) async {
        switch req.method {
        case "initialize":
            await writer.sendObject([
                "jsonrpc": "2.0", "id": req.id ?? NSNull(),
                "result": [
                    "protocolVersion": "2025-06-18",
                    "capabilities": ["tools": ["listChanged": false]],
                    "serverInfo": ["name": "ada-agent", "version": AgentVersion.value],
                ],
            ])
        case "ping":
            await writer.sendObject(["jsonrpc": "2.0", "id": req.id ?? NSNull(), "result": [:]])
        case "tools/list":
            let tools = registry.list.map { tool -> [String: Any] in
                let schema = (try? JSONSerialization.jsonObject(with: Data(tool.schemaJSON.utf8))) ?? [:]
                return ["name": tool.name, "description": tool.description, "inputSchema": schema]
            }
            await writer.sendObject(["jsonrpc": "2.0", "id": req.id ?? NSNull(),
                                     "result": ["tools": tools]])
        case "tools/call":
            guard let name = req.params?["name"] as? String,
                  let tool = registry.tool(named: name) else {
                await sendError(req, RPCError(code: -32602, message: "未知工具"))
                return
            }
            let argsObject = req.params?["arguments"] as? [String: Any] ?? [:]
            let args = (try? JSONSerialization.data(withJSONObject: argsObject)) ?? Data()
            let context = ToolContext(channel: channel, notifications: writer)
            let task = Task {
                do {
                    let result = try await tool.run(args, context)
                    await self.writer.sendObject(["jsonrpc": "2.0", "id": req.id ?? NSNull(), "result": result])
                } catch is CancellationError {
                    await self.sendError(req, RPCError(code: -32001, message: "exec 已取消，进程树已终止"))
                } catch let e as RPCError {
                    await self.sendError(req, e)
                } catch {
                    await self.sendError(req, RPCError(code: -32603, message: String(describing: error)))
                }
                self.inFlight.removeValue(forKey: req.idKey)
            }
            inFlight[req.idKey] = task
            await task.value
        default:
            await sendError(req, RPCError(code: -32601, message: "未知方法 \(req.method)"))
        }
    }

    private func handleNotification(_ req: RPCRequest) async {
        guard req.method == "notifications/cancelled",
              let requestID = req.params?["requestId"] else { return }
        inFlight["\(requestID)"]?.cancel()
    }

    private func sendError(_ req: RPCRequest, _ error: RPCError) async {
        await writer.sendObject([
            "jsonrpc": "2.0", "id": req.id ?? NSNull(),
            "error": ["code": error.code, "message": error.message],
        ])
    }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter MCPServerTests`
Expected: PASS（2 tests）。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaAgent/MCP AdaCore/Tests/AdaAgentTests/MCPServerTests.swift
git commit -m "feat(adacore): MCP NDJSON 框架与 JSON-RPC 分发"
```

---

### Task 7: exec 工具（spawn/流式/退出码）

**Files:**
- Create: `AdaCore/Sources/AdaAgent/Tools/ShellQuote.swift`
- Create: `AdaCore/Sources/AdaAgent/Tools/ProcessSpawner.swift`
- Create: `AdaCore/Sources/AdaAgent/Tools/OutputBudget.swift`
- Create: `AdaCore/Sources/AdaAgent/Tools/ExecTool.swift`
- Create: `AdaCore/Tests/AdaAgentTests/ExecToolTests.swift`
- Create: `AdaCore/Tests/AdaAgentTests/Support.swift`（共享测试辅助）

**Interfaces:**
- Produces: `ExecOptions`、`registerExecTools(_:options:)`、`shellQuote`、`buildCommandLine`、`spawnShell`、`waitExitCode`、`killTree`、`OutputBudget`。

- [ ] **Step 1: 写共享测试辅助**

`Support.swift`：建立一对会话，acceptor 侧跑 MCPServer，返回客户端通道；提供 `sendRequest`、`readLine`、`readUntilResponse`（允许 error 响应）、`makeExecRegistry`。

```swift
import Foundation
import XCTest
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

func makeMCPChannel(registry: ToolRegistry) async throws -> (Session, Channel) {
    let (ta, tb) = await PipeTransport.pair()
    let server = Session(transport: tb, role: .acceptor) { ch, _ in
        Task { await MCPServer(channel: ch, registry: registry).serve() }
    }
    let client = Session(transport: ta, role: .initiator, handler: nil)
    let ch = try await client.openChannel(Data(#"{"type":"exec"}"#.utf8))
    _ = server
    return (client, ch)
}

func readJSONLine(_ ch: Channel) async throws -> [String: Any] {
    var buf = Data()
    while true {
        guard let chunk = try await ch.read() else { throw ChannelError.closedPipe }
        buf.append(chunk)
        if let idx = buf.firstIndex(of: 0x0a) {
            return try JSONSerialization.jsonObject(with: Data(buf[..<idx])) as! [String: Any]
        }
    }
}

func sendJSON(_ ch: Channel, _ object: [String: Any]) async throws {
    try await ch.write(try JSONSerialization.data(withJSONObject: object) + Data([0x0a]))
}

func execRegistry(_ options: ExecOptions = ExecOptions()) -> ToolRegistry {
    var registry = ToolRegistry()
    registerExecTools(&registry, options: options)
    return registry
}
```

- [ ] **Step 2: 写失败测试**

`ExecToolTests.swift`：

```swift
import XCTest
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

final class ExecToolTests: XCTestCase {
    private func run(_ arguments: [String: Any], options: ExecOptions = ExecOptions()) async throws -> ([String: Any], String) {
        let (client, ch) = try await makeMCPChannel(registry: execRegistry(options))
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
        _ = try await readJSONLine(ch)
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                "params": ["name": "exec", "arguments": arguments]])
        var output = Data()
        while true {
            let message = try await readJSONLine(ch)
            if let method = message["method"] as? String,
               method == "ada/stdout" || method == "ada/stderr" {
                let b64 = (message["params"] as? [String: Any])?["data"] as? String ?? ""
                if method == "ada/stdout" { output.append(Data(base64Encoded: b64) ?? Data()) }
            } else if message["id"] != nil {
                await client.close()
                return (message["result"] as? [String: Any] ?? [:], String(decoding: output, as: UTF8.self))
            }
        }
    }

    func testEchoAndExitCode() async throws {
        let (result, out) = try await run(["command": "echo", "args": ["hello"]])
        XCTAssertEqual(out, "hello\n")
        XCTAssertEqual(result["exitCode"] as? Int, 0)
        XCTAssertEqual(result["truncated"] as? Bool, false)
    }

    func testChineseOutput() async throws {
        let (_, out) = try await run(["command": "printf", "args": ["中文测试"]])
        XCTAssertEqual(out, "中文测试")
    }

    func testNonZeroExit() async throws {
        let (result, _) = try await run(["command": "sh", "args": ["-c", "exit 7"]])
        XCTAssertEqual(result["exitCode"] as? Int, 7)
    }

    func testArgsAreQuoted() async throws {
        let (_, out) = try await run(["command": "printf", "args": ["%s", "a b; echo hacked"]])
        XCTAssertEqual(out, "a b; echo hacked")
    }
}
```

- [ ] **Step 3: 运行确认失败**

Run: `cd AdaCore && swift test --filter ExecToolTests`
Expected: 编译失败。

- [ ] **Step 4: 实现**

`ShellQuote.swift`：

```swift
import Foundation

public func shellQuote(_ s: String) -> String {
    if s.isEmpty { return "''" }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

public func buildCommandLine(_ command: String, args: [String]) -> String {
    ([command] + args.map(shellQuote)).joined(separator: " ")
}
```

`ProcessSpawner.swift`：

```swift
import Foundation
import Darwin

public struct SpawnedProcess {
    public let pid: pid_t
    public let stdout: FileHandle
    public let stderr: FileHandle
}

public enum SpawnError: Error {
    case pipeFailed
    case posix(Int32)
}

public func spawnShell(commandLine: String, cwd: String?, env overrides: [String: String]) throws -> SpawnedProcess {
    var outFD: [Int32] = [-1, -1]
    var errFD: [Int32] = [-1, -1]
    guard pipe(&outFD) == 0 else { throw SpawnError.pipeFailed }
    guard pipe(&errFD) == 0 else {
        close(outFD[0]); close(outFD[1])
        throw SpawnError.pipeFailed
    }
    defer { close(outFD[1]); close(errFD[1]) }

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, outFD[1], STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, errFD[1], STDERR_FILENO)
    for fd in [outFD[0], outFD[1], errFD[0], errFD[1]] {
        posix_spawn_file_actions_addclose(&actions, fd)
    }
    if let cwd { _ = posix_spawn_file_actions_addchdir_np(&actions, cwd) }

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attr, 0)

    var environment = ProcessInfo.processInfo.environment
    for (key, value) in overrides { environment[key] = value }
    var argv: [UnsafeMutablePointer<CChar>?] = ["/bin/sh", "-c", commandLine].map { strdup($0) }
    argv.append(nil)
    var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
    envp.append(nil)
    defer {
        argv.forEach { free($0) }
        envp.forEach { free($0) }
    }

    var pid: pid_t = 0
    let rc = argv.withUnsafeMutableBufferPointer { argvBuf in
        envp.withUnsafeMutableBufferPointer { envBuf in
            posix_spawn(&pid, "/bin/sh", &actions, &attr, argvBuf.baseAddress, envBuf.baseAddress)
        }
    }
    guard rc == 0 else {
        close(outFD[0]); close(errFD[0])
        throw SpawnError.posix(rc)
    }
    return SpawnedProcess(
        pid: pid,
        stdout: FileHandle(fileDescriptor: outFD[0], closeOnDealloc: true),
        stderr: FileHandle(fileDescriptor: errFD[0], closeOnDealloc: true)
    )
}

public func waitExitCode(_ pid: pid_t) -> Int32 {
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 {
        if errno == EINTR { continue }
        return -1
    }
    if status & 0x7f == 0 { return (status >> 8) & 0xff }
    return -(status & 0x7f)
}

public func killTree(_ pid: pid_t) {
    _ = kill(-pid, SIGKILL)
}
```

`OutputBudget.swift`：

```swift
import Foundation

public actor OutputBudget {
    private var remaining: Int
    public private(set) var truncated = false
    public init(limit: Int) { remaining = limit }

    public func take(_ count: Int) -> Int {
        if truncated || remaining <= 0 {
            truncated = true
            return 0
        }
        if count <= remaining {
            remaining -= count
            return count
        }
        let send = remaining
        remaining = 0
        truncated = true
        return send
    }
}
```

`ExecTool.swift`：

```swift
import Foundation
import AdaProtocol

public struct ExecOptions: Sendable {
    public var maxOutputBytes: Int = 16 << 20
    public var readGrace: Duration = .seconds(1)
    public init() {}
}

public func registerExecTools(_ registry: inout ToolRegistry, options: ExecOptions) {
    registry.register(Tool(
        name: "exec",
        description: "执行命令（/bin/sh -c，流式输出）",
        schemaJSON: #"{"type":"object","required":["command"],"properties":{"command":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"cwd":{"type":"string"},"env":{"type":"object"},"timeoutMs":{"type":"integer"}}}"#
    ) { args, context in
        try await runExec(args, context: context, options: options)
    })
}

private func runExec(_ raw: Data, context: ToolContext, options: ExecOptions) async throws -> [String: Any] {
    guard let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
          let command = object["command"] as? String, !command.isEmpty else {
        throw RPCError(code: -32602, message: "command 必填")
    }
    let args = object["args"] as? [String] ?? []
    let cwd = object["cwd"] as? String
    let env = object["env"] as? [String: String] ?? [:]
    let timeoutMs = (object["timeoutMs"] as? NSNumber)?.int64Value ?? 0
    if timeoutMs < 0 { throw RPCError(code: -32602, message: "timeoutMs 非法") }

    let line = buildCommandLine(command, args: args)
    let spawned: SpawnedProcess
    do {
        spawned = try spawnShell(commandLine: line, cwd: cwd, env: env)
    } catch {
        throw RPCError(code: -32603, message: "启动失败: \(error)")
    }

    let budget = OutputBudget(limit: options.maxOutputBytes)
    let latch = CompletionLatch(2)
    let stdoutTask = Task {
        for await chunk in pipeStream(spawned.stdout, latch: latch) {
            let n = await budget.take(chunk.count)
            if n > 0 { await context.notifications.notification(method: "ada/stdout", data: Data(chunk.prefix(n))) }
        }
    }
    let stderrTask = Task {
        for await chunk in pipeStream(spawned.stderr, latch: latch) {
            let n = await budget.take(chunk.count)
            if n > 0 { await context.notifications.notification(method: "ada/stderr", data: Data(chunk.prefix(n))) }
        }
    }

    let cancelled = AtomicFlag()
    let timedOut = AtomicFlag()
    let waitTask = Task.detached { waitExitCode(spawned.pid) }
    var timeoutTask: Task<Void, Never>?
    if timeoutMs > 0 {
        timeoutTask = Task {
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            if !Task.isCancelled { timedOut.set(); killTree(spawned.pid) }
        }
    }
    let exitCode: Int32 = await withTaskCancellationHandler {
        await waitTask.value
    } onCancel: {
        cancelled.set()
        killTree(spawned.pid)
    }
    timeoutTask?.cancel()

    if !(await latch.wait(timeout: options.readGrace)) {
        spawned.stdout.closeFile()
        spawned.stderr.closeFile()
        _ = await latch.wait(timeout: options.readGrace)
    }
    _ = await (stdoutTask.value, stderrTask.value)

    if timedOut.get {
        throw RPCError(code: -32001, message: "exec 超时（\(timeoutMs) ms），进程树已终止")
    }
    if cancelled.get || Task.isCancelled {
        throw RPCError(code: -32001, message: "exec 已取消，进程树已终止")
    }
    return ["exitCode": Int(exitCode), "truncated": await budget.truncated]
}

private func pipeStream(_ handle: FileHandle, latch: CompletionLatch) -> AsyncStream<Data> {
    AsyncStream { continuation in
        handle.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                continuation.finish()
                Task { await latch.done() }
            } else {
                continuation.yield(data)
            }
        }
    }
}

public final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    public init() {}
    public func set() { lock.lock(); value = true; lock.unlock() }
    public var get: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

public actor CompletionLatch {
    private var remaining: Int
    private var waiter: CheckedContinuation<Bool, Never>?
    public init(_ count: Int) { remaining = count }
    public func done() {
        remaining -= 1
        if remaining == 0 { waiter?.resume(returning: true); waiter = nil }
    }
    public func wait(timeout: Duration) async -> Bool {
        if remaining == 0 { return true }
        return await withCheckedContinuation { cont in
            waiter = cont
            Task { try? await Task.sleep(for: timeout); await self.timeout() }
        }
    }
    private func timeout() { waiter?.resume(returning: false); waiter = nil }
}
```

- [ ] **Step 5: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter ExecToolTests`
Expected: PASS（4 tests）。

- [ ] **Step 6: 提交**

```bash
git add AdaCore/Sources/AdaAgent/Tools AdaCore/Tests/AdaAgentTests/ExecToolTests.swift \
  AdaCore/Tests/AdaAgentTests/Support.swift
git commit -m "feat(adacore): exec 工具与流式输出"
```

---

### Task 8: exec 超时/取消/截断

**Files:**
- Modify: `AdaCore/Sources/AdaAgent/Tools/ExecTool.swift`（补齐缺口）
- Create: `AdaCore/Tests/AdaAgentTests/ExecTimeoutTests.swift`

**Interfaces:**
- 复用 Task 7 的 `ExecOptions`/`AtomicFlag`/`CompletionLatch`。

- [ ] **Step 1: 写测试**

```swift
import XCTest
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

final class ExecTimeoutTests: XCTestCase {
    func testTimeoutKillsProcessGroup() async throws {
        let (client, ch) = try await makeMCPChannel(registry: execRegistry())
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
        _ = try await readJSONLine(ch)
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                "params": ["name": "exec", "arguments": [
                                    "command": "sh", "args": ["-c", "sleep 30783 & wait"], "timeoutMs": 200,
                                ]]])
        let response = try await readJSONLine(ch)
        XCTAssertEqual(((response["error"] as? [String: Any])?["code"]) as? Int, -32001)
        try await Task.sleep(for: .milliseconds(300))
        let ps = try runPS()
        XCTAssertFalse(ps.contains("sleep 30783"), "超时后仍有残留子进程")
        await client.close()
    }

    func testOutputTruncation() async throws {
        let options = ExecOptions(maxOutputBytes: 1024, readGrace: .seconds(1))
        let (client, ch) = try await makeMCPChannel(registry: execRegistry(options))
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
        _ = try await readJSONLine(ch)
        try await sendJSON(ch, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                "params": ["name": "exec", "arguments": [
                                    "command": "sh", "args": ["-c", "yes A | head -c 4096"],
                                ]]])
        var result: [String: Any] = [:]
        while true {
            let message = try await readJSONLine(ch)
            if message["id"] != nil { result = message["result"] as? [String: Any] ?? [:]; break }
        }
        XCTAssertEqual(result["truncated"] as? Bool, true)
        XCTAssertEqual(result["exitCode"] as? Int, 0)
        await client.close()
    }

    private func runPS() throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-eo", "pid=,command="]
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run(); p.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
}
```

- [ ] **Step 2: 运行**

Run: `cd AdaCore && swift test --filter ExecTimeoutTests`
Expected: PASS；若失败，按 Step 3 修正实现。

- [ ] **Step 3: 修正实现**

确认 `runExec`：
- `timeoutTask` 在 `waitpid` 返回后取消；
- `onCancel` 与超时均调用 `killTree(pid)`；
- 退出码按 `status & 0x7f` 判定信号；
- 超时/取消返回 `-32001`；
- 预算耗尽后继续排空但不再发通知，`truncated=true`。

- [ ] **Step 4: 提交**

```bash
git add AdaCore/Sources/AdaAgent/Tools/ExecTool.swift AdaCore/Tests/AdaAgentTests/ExecTimeoutTests.swift
git commit -m "feat(adacore): exec 超时杀树、取消与截断"
```

---

### Task 9: 文件工具六件套

**Files:**
- Create: `AdaCore/Sources/AdaAgent/Tools/FileTools.swift`
- Create: `AdaCore/Tests/AdaAgentTests/FileToolsTests.swift`

**Interfaces:**
- Produces: `registerFileTools(_:)`；行为、错误码、字段名与 Go `tools_file.go` 一致。

- [ ] **Step 1: 写失败测试**

```swift
import XCTest
@testable import AdaAgent
import TestSupport

final class FileToolsTests: XCTestCase {
    private func call(_ tool: String, _ args: [String: Any]) async throws -> [String: Any] {
        var registry = ToolRegistry()
        registerFileTools(&registry)
        guard let t = registry.tool(named: tool) else { throw RPCError(code: -32602, message: "no tool") }
        let context = ToolContext(channel: try await dummyChannel(), notifications: NDJSONWriter(channel: try await dummyChannel()))
        return try await t.run(try JSONSerialization.data(withJSONObject: args), context)
    }

    private func dummyChannel() async throws -> Channel {
        throw XCTSkip("由 makeMCPChannel 提供；实现时改为复用 Support 的通道")
    }

    func testWriteReadRoundtrip() async throws {
        let path = NSTemporaryDirectory() + "ada-\(UUID().uuidString).bin"
        let payload = Data("hello ada".utf8)
        let w = try await call("file_write", ["path": path, "data": payload.base64EncodedString()])
        XCTAssertEqual(w["written"] as? Int, payload.count)
        let r = try await call("file_read", ["path": path])
        XCTAssertEqual(r["data"] as? String, payload.base64EncodedString())
        XCTAssertEqual(r["totalSize"] as? Int, payload.count)
        XCTAssertEqual(r["eof"] as? Bool, true)
        try? FileManager.default.removeItem(atPath: path)
    }

    func testReadPagination() async throws {
        let path = NSTemporaryDirectory() + "ada-\(UUID().uuidString).bin"
        try Data("0123456789".utf8).write(to: URL(fileURLWithPath: path))
        let r = try await call("file_read", ["path": path, "offset": 3, "limit": 4])
        XCTAssertEqual(Data(base64Encoded: r["data"] as! String), Data("3456".utf8))
        XCTAssertEqual(r["eof"] as? Bool, false)
        try? FileManager.default.removeItem(atPath: path)
    }

    func testEditUniqueAndNonUnique() async throws {
        let path = NSTemporaryDirectory() + "ada-\(UUID().uuidString).txt"
        try Data("foo bar foo".utf8).write(to: URL(fileURLWithPath: path))
        let r = try await call("file_edit", ["path": path, "oldText": "bar", "newText": "baz"])
        XCTAssertEqual(r["replaced"] as? Int, 1)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "foo baz foo")
        do {
            _ = try await call("file_edit", ["path": path, "oldText": "foo", "newText": "x"])
            XCTFail("应 -32002")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32002) }
        try? FileManager.default.removeItem(atPath: path)
    }

    func testMissingParentRejected() async throws {
        let path = NSTemporaryDirectory() + "missing-\(UUID().uuidString)/x.bin"
        do {
            _ = try await call("file_write", ["path": path, "data": ""])
            XCTFail("应 -32602")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32602) }
    }

    func testListStatDelete() async throws {
        let dir = NSTemporaryDirectory() + "ada-list-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: URL(fileURLWithPath: dir + "/a.txt"))
        try Data("12".utf8).write(to: URL(fileURLWithPath: dir + "/b.txt"))
        let list = try await call("file_list", ["path": dir])
        let entries = list["entries"] as! [[String: Any]]
        XCTAssertEqual(entries.map { $0["name"] as! String }, ["a.txt", "b.txt"])
        let stat = try await call("file_stat", ["path": dir + "/a.txt"])
        XCTAssertEqual(stat["size"] as? Int, 1)
        XCTAssertEqual(stat["isDir"] as? Bool, false)
        _ = try await call("file_delete", ["path": dir + "/a.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/a.txt"))
        try? FileManager.default.removeItem(atPath: dir)
    }
}
```

> 实现测试辅助：`call` 直接构造 `ToolContext`，通道用 `makeMCPChannel(registry: ToolRegistry())` 返回的客户端通道即可；把 `dummyChannel` 删掉，改为在 `call` 开头 `let (_, ch) = try await makeMCPChannel(registry: ToolRegistry())`，`ToolContext(channel: ch, notifications: NDJSONWriter(channel: ch))`。文件工具不写通知，通道仅用于构造上下文。

- [ ] **Step 2: 运行确认失败**

Run: `cd AdaCore && swift test --filter FileToolsTests`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`FileTools.swift`（完整实现）：

```swift
import Foundation
import Darwin
import AdaProtocol

public func registerFileTools(_ registry: inout ToolRegistry) {
    registry.register(Tool(name: "file_read", description: "读文件（分页，base64）",
        schemaJSON: #"{"type":"object","required":["path"],"properties":{"path":{"type":"string"},"offset":{"type":"integer","default":0},"limit":{"type":"integer","default":262144}}}"#) { args, _ in
        try readFile(args)
    })
    registry.register(Tool(name: "file_write", description: "写文件（base64）",
        schemaJSON: #"{"type":"object","required":["path","data"],"properties":{"path":{"type":"string"},"data":{"type":"string"},"mode":{"type":"integer","default":420}}}"#) { args, _ in
        try writeFile(args)
    })
    registry.register(Tool(name: "file_edit", description: "编辑文件（oldText 唯一匹配替换）",
        schemaJSON: #"{"type":"object","required":["path","oldText","newText"],"properties":{"path":{"type":"string"},"oldText":{"type":"string"},"newText":{"type":"string"}}}"#) { args, _ in
        try editFile(args)
    })
    registry.register(Tool(name: "file_list", description: "列目录（单层非递归）",
        schemaJSON: #"{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}"#) { args, _ in
        try listDir(args)
    })
    registry.register(Tool(name: "file_stat", description: "文件元信息",
        schemaJSON: #"{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}"#) { args, _ in
        try statPath(args)
    })
    registry.register(Tool(name: "file_delete", description: "删除文件/空目录",
        schemaJSON: #"{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}"#) { args, _ in
        try deletePath(args)
    })
}

private let fileReadDefaultLimit = 262_144
private let maxFileReadLimit = 32 << 20
private let maxFileEditBytes = 32 << 20

private func obj(_ data: Data) -> [String: Any] {
    ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
}

private func notFound(_ path: String) -> RPCError {
    RPCError(code: -32003, message: "目标不存在: \(path)")
}

private func requirePath(_ o: [String: Any]) throws -> String {
    guard let path = o["path"] as? String, !path.isEmpty else {
        throw RPCError(code: -32602, message: "path 必填")
    }
    return path
}

private func isRegular(_ path: String) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0 else { return false }
    return (st.st_mode & S_IFMT) == S_IFREG
}

private func readFile(_ raw: Data) throws -> [String: Any] {
    let o = obj(raw)
    let path = try requirePath(o)
    let offset = (o["offset"] as? NSNumber)?.int64Value ?? 0
    var limit = (o["limit"] as? NSNumber)?.int64Value ?? 0
    if limit <= 0 { limit = Int64(fileReadDefaultLimit) }
    if limit > Int64(maxFileReadLimit) { limit = Int64(maxFileReadLimit) }
    if offset < 0 { throw RPCError(code: -32602, message: "offset 不得为负") }
    guard isRegular(path) else {
        var st = stat()
        guard stat(path, &st) == 0 else { throw notFound(path) }
        throw RPCError(code: -32602, message: "仅支持普通文件: \(path)")
    }
    let attrs = try FileManager.default.attributesOfItem(atPath: path)
    let total = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    var data = Data()
    var eof = false
    while data.count < Int(limit) {
        let remaining = Int(limit) - data.count
        let chunk = try handle.read(upToCount: remaining) ?? Data()
        if chunk.isEmpty { eof = true; break }
        data.append(chunk)
        if chunk.count < remaining { eof = true; break }
    }
    if data.isEmpty && offset >= total { eof = true }
    return ["data": data.base64EncodedString(), "totalSize": Int(total), "eof": eof]
}

private func writeFile(_ raw: Data) throws -> [String: Any] {
    let o = obj(raw)
    guard let path = o["path"] as? String, !path.isEmpty,
          let b64 = o["data"] as? String else {
        throw RPCError(code: -32602, message: "path/data 必填")
    }
    guard let data = Data(base64Encoded: b64) else {
        throw RPCError(code: -32602, message: "data 非合法 base64")
    }
    let parent = (path as NSString).deletingLastPathComponent
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: path) {
        guard isRegular(path) else { throw RPCError(code: -32602, message: "仅支持普通文件: \(path)") }
    } else {
        guard !parent.isEmpty,
              FileManager.default.fileExists(atPath: parent, isDirectory: &isDir),
              isDir.boolValue else {
            throw RPCError(code: -32602, message: "目标目录不存在或不可用: \(parent)")
        }
    }
    do { try data.write(to: URL(fileURLWithPath: path), options: .atomic) }
    catch { throw RPCError(code: -32003, message: "写入失败: \(error)") }
    return ["written": data.count]
}

private func editFile(_ raw: Data) throws -> [String: Any] {
    let o = obj(raw)
    guard let path = o["path"] as? String, !path.isEmpty,
          let oldText = o["oldText"] as? String, !oldText.isEmpty,
          let newText = o["newText"] as? String else {
        throw RPCError(code: -32602, message: "path/oldText 必填")
    }
    guard isRegular(path) else { throw notFound(path) }
    let attrs = try FileManager.default.attributesOfItem(atPath: path)
    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    if size > Int64(maxFileEditBytes) {
        throw RPCError(code: -32602, message: "文件过大（\(size) 字节），file_edit 需整文件读入")
    }
    guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { throw notFound(path) }
    var count = 0
    var cursor = content.startIndex
    while let r = content.range(of: oldText, range: cursor..<content.endIndex) {
        count += 1
        cursor = r.upperBound
    }
    if count == 0 { throw RPCError(code: -32002, message: "oldText 未在文件中出现（-32002：需唯一匹配）") }
    if count > 1 { throw RPCError(code: -32002, message: "oldText 出现 \(count) 次，必须唯一") }
    guard let r = content.range(of: oldText) else { throw RPCError(code: -32002, message: "oldText 未出现") }
    let updated = content.replacingCharacters(in: r, with: newText)
    do { try updated.write(toFile: path, atomically: true, encoding: .utf8) }
    catch { throw RPCError(code: -32003, message: "写回失败: \(error)") }
    return ["replaced": 1]
}

private func listDir(_ raw: Data) throws -> [String: Any] {
    let path = try requirePath(obj(raw))
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { throw notFound(path) }
    var entries: [[String: Any]] = []
    for name in names.sorted() {
        let full = (path as NSString).appendingPathComponent(name)
        var st = stat()
        guard lstat(full, &st) == 0 else { continue }
        entries.append([
            "name": name,
            "size": Int(st.st_size),
            "isDir": (st.st_mode & S_IFMT) == S_IFDIR,
            "modTime": rfc3339(Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))),
        ])
    }
    return ["entries": entries]
}

private func statPath(_ raw: Data) throws -> [String: Any] {
    let path = try requirePath(obj(raw))
    var st = stat()
    guard stat(path, &st) == 0 else { throw notFound(path) }
    return [
        "size": Int(st.st_size),
        "isDir": (st.st_mode & S_IFMT) == S_IFDIR,
        "modTime": rfc3339(Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))),
        "mode": modeString(st.st_mode),
    ]
}

private func deletePath(_ raw: Data) throws -> [String: Any] {
    let path = try requirePath(obj(raw))
    var st = stat()
    guard lstat(path, &st) == 0 else { throw notFound(path) }
    if (st.st_mode & S_IFMT) == S_IFDIR {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        if !entries.isEmpty { throw RPCError(code: -32602, message: "目录非空，v1 不支持递归删除") }
    }
    do { try FileManager.default.removeItem(atPath: path) }
    catch { throw RPCError(code: -32003, message: "删除失败: \(error)") }
    return ["deleted": true]
}

private func rfc3339(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter.string(from: date)
}

private func modeString(_ mode: mode_t) -> String {
    let type: Character
    switch mode & S_IFMT {
    case S_IFDIR: type = "d"
    case S_IFLNK: type = "l"
    default: type = "-"
    }
    let chars: [Character] = [
        (mode & S_IRUSR) != 0 ? "r" : "-", (mode & S_IWUSR) != 0 ? "w" : "-", (mode & S_IXUSR) != 0 ? "x" : "-",
        (mode & S_IRGRP) != 0 ? "r" : "-", (mode & S_IWGRP) != 0 ? "w" : "-", (mode & S_IXGRP) != 0 ? "x" : "-",
        (mode & S_IROTH) != 0 ? "r" : "-", (mode & S_IWOTH) != 0 ? "w" : "-", (mode & S_IXOTH) != 0 ? "x" : "-",
    ]
    return String([type] + chars)
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter FileToolsTests`
Expected: PASS（5 tests）。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaAgent/Tools/FileTools.swift AdaCore/Tests/AdaAgentTests/FileToolsTests.swift
git commit -m "feat(adacore): 文件工具六件套"
```

---

### Task 10: tcp-forward 桥接

**Files:**
- Create: `AdaCore/Sources/AdaAgent/Forward.swift`
- Create: `AdaCore/Tests/AdaAgentTests/ForwardTests.swift`

**Interfaces:**
- Produces: `Forward.run(channel:dialAddr:) async -> Error?`；语义对齐 Go `internal/agent/forward.go`。

- [ ] **Step 1: 写失败测试**

```swift
import XCTest
import Network
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

final class ForwardTests: XCTestCase {
    func testEchoRoundtripAndHalfClose() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            func recv() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
                    if let data, !data.isEmpty {
                        conn.send(content: data, completion: .contentProcessed { _ in recv() })
                    } else if isComplete {
                        conn.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                  completion: .contentProcessed { _ in conn.cancel() })
                    }
                }
            }
            recv()
        }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 2)
        let port = listener.port!.rawValue

        let (clientTr, agentTr) = await PipeTransport.pair()
        let client = Session(transport: clientTr, role: .initiator, handler: nil)
        let agent = Session(transport: agentTr, role: .acceptor) { ch, _ in
            Task { _ = await Forward.run(channel: ch, dialAddr: "127.0.0.1:\(port)") }
        }
        let open = try OpenPayload(type: .tcpForward, target: "local", dialAddr: "127.0.0.1:\(port)").json()
        let ch = try await client.openChannel(open)
        try await ch.write(Data("ping".utf8))
        var got = Data()
        while got.count < 4, let chunk = try await ch.read() { got.append(chunk) }
        XCTAssertEqual(got, Data("ping".utf8))
        await ch.close()
        while let _ = try await ch.read() {} // 排空至 EOF
        listener.cancel()
        await client.close(); await agent.close()
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd AdaCore && swift test --filter ForwardTests`
Expected: 编译失败。

- [ ] **Step 3: 实现**

```swift
import Foundation
import Network
import AdaProtocol

public enum Forward {
    public static func run(channel: Channel, dialAddr: String) async -> Error? {
        guard let (host, port) = parse(dialAddr) else {
            await channel.close(reason: .rejected)
            return nil
        }
        let queue = DispatchQueue(label: "ada.forward")
        let conn = NWConnection(host: NWEndpoint.Host(host),
                                port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        do {
            try await start(conn, queue: queue)
        } catch {
            await channel.close(reason: .rejected)
            drain(channel)
            return error
        }
        defer { conn.cancel() }

        let peerClosed = AtomicFlag()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    do {
                        guard let chunk = try await channel.read() else { break }
                        try await send(conn, chunk)
                    } catch {
                        if error is CloseError { peerClosed.set() }
                        conn.cancel()
                        return
                    }
                }
                try? await sendFinal(conn) // 半关闭：FIN
            }
            group.addTask {
                do {
                    while true {
                        let chunk = try await receive(conn)
                        if chunk.isEmpty { break }
                        try await channel.write(chunk)
                    }
                    await channel.close()
                } catch {
                    if peerClosed.get {
                        await channel.close()
                        drain(channel)
                    } else {
                        await channel.close(reason: .protocolViolation)
                        conn.cancel()
                        drain(channel)
                    }
                }
            }
            await group.waitForAll()
        }
        return nil
    }

    private static func parse(_ addr: String) -> (String, UInt16)? {
        let parts = addr.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let port = UInt16(parts[1]), !parts[0].isEmpty else { return nil }
        return (String(parts[0]), port)
    }

    private static func start(_ conn: NWConnection, queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            conn.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    cont.resume()
                case .failed(let error):
                    resumed = true
                    cont.resume(throwing: error)
                case .cancelled:
                    resumed = true
                    cont.resume(throwing: TransportError.closed)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    private static func send(_ conn: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    private static func sendFinal(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: nil, contentContext: .finalMessage, isComplete: true,
                      completion: .contentProcessed { error in
                          if let error { cont.resume(throwing: error) } else { cont.resume() }
                      })
        }
    }

    private static func receive(_ conn: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error { cont.resume(throwing: error); return }
                if let data, !data.isEmpty { cont.resume(returning: data); return }
                if isComplete { cont.resume(returning: Data()); return }
                cont.resume(returning: Data())
            }
        }
    }

    private static func drain(_ channel: Channel) {
        Task {
            while let _ = try? await channel.read() {}
        }
    }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter ForwardTests`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaAgent/Forward.swift AdaCore/Tests/AdaAgentTests/ForwardTests.swift
git commit -m "feat(adacore): tcp-forward 桥接"
```

---

### Task 11: Agent 重连循环与通道路由

**Files:**
- Create: `AdaCore/Sources/AdaAgent/Status.swift`
- Create: `AdaCore/Sources/AdaAgent/Agent.swift`
- Create: `AdaCore/Tests/AdaAgentTests/AgentTests.swift`
- Modify: `AdaCore/Sources/AdaAgent/MCP/ToolRegistry.swift`（追加 `default(exec:)`）

**Interfaces:**
- Produces: `AgentConfig`、`AgentOptions`、`RelayState`、`AgentStatus`、`Agent.run()`/`stop()`/`status()`、`ToolRegistry.default(exec:)`。

- [ ] **Step 1: 写失败测试**

```swift
import XCTest
@testable import AdaProtocol
@testable import AdaTransport
@testable import AdaAgent
import TestSupport

final class AgentTests: XCTestCase {
    func testConnectAttachDetachAndReconnect() async throws {
        let dialer = await ScriptedDialer.make(transports: 2)
        var options = AgentOptions()
        options.dialer = { url, headers in try await dialer.next(url, headers) }
        options.statusProbe = { _, _ in nil }
        options.registerTimeout = .seconds(1)
        options.keepaliveInterval = .seconds(30)
        options.keepaliveTimeout = .seconds(5)
        options.backoffBase = .milliseconds(20)
        options.backoffMax = .milliseconds(20)
        options.backoffJitter = 0

        let agent = Agent(config: AgentConfig(
            relayURL: URL(string: "https://relay.test")!, token: "tok", name: "mac-mini"),
            options: options)
        let task = Task { try await agent.run() }
        defer { task.cancel() }

        let first = await dialer.relay(0)
        _ = await first.nextEvent(timeout: .seconds(2))
        try await first.sendEvent(Data(#"{"type":"registered","protoVersion":1,"machineName":"mac-mini","attached":false}"#.utf8))
        try await first.sendEvent(Data(#"{"type":"attach","client":"c1","channels":1}"#.utf8))
        try await Task.sleep(for: .milliseconds(100))
        let s1 = await agent.status()
        XCTAssertEqual(s1.state, .connected)
        XCTAssertEqual(s1.attachedCount, 1)

        await first.close()
        let second = await dialer.relay(1)
        _ = await second.nextEvent(timeout: .seconds(2))
        try await second.sendEvent(Data(#"{"type":"registered","protoVersion":1,"machineName":"mac-mini","attached":true}"#.utf8))
        try await Task.sleep(for: .milliseconds(100))
        let s2 = await agent.status()
        XCTAssertEqual(s2.state, .connected)
        XCTAssertEqual(s2.attachedCount, 1)
        await agent.stop()
        await second.close()
        _ = try? await task.value
    }
}

actor ScriptedDialer {
    private var clientSide: [PipeTransport]
    private var relaySide: [PipeTransport]
    private var index = 0

    private init(client: [PipeTransport], relay: [PipeTransport]) {
        clientSide = client
        relaySide = relay
    }

    static func make(transports: Int) async -> ScriptedDialer {
        var client: [PipeTransport] = []
        var relay: [PipeTransport] = []
        for _ in 0..<transports {
            let (a, b) = await PipeTransport.pair()
            client.append(a)
            relay.append(b)
        }
        return ScriptedDialer(client: client, relay: relay)
    }

    func next(_ url: URL, _ headers: [String: String]) async throws -> Transport {
        defer { index += 1 }
        return clientSide[index]
    }

    func relay(_ i: Int) -> Session {
        Session(transport: relaySide[i], role: .initiator, handler: nil)
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd AdaCore && swift test --filter AgentTests`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`Status.swift`：

```swift
import Foundation

public enum RelayState: String, Sendable {
    case connecting, connected, reconnecting, stopped
}

public struct AgentStatus: Sendable, Equatable {
    public var state: RelayState
    public var attachedCount: Int
    public var lastError: String?
    public init(state: RelayState, attachedCount: Int = 0, lastError: String? = nil) {
        self.state = state
        self.attachedCount = attachedCount
        self.lastError = lastError
    }
}
```

`ToolRegistry.swift` 追加：

```swift
extension ToolRegistry {
    public static func `default`(exec: ExecOptions) -> ToolRegistry {
        var registry = ToolRegistry()
        registerExecTools(&registry, options: exec)
        registerFileTools(&registry)
        return registry
    }
}
```

`Agent.swift`：

```swift
import Foundation
import AdaProtocol
import AdaTransport

public struct AgentConfig: Sendable {
    public var relayURL: URL
    public var token: String
    public var name: String
    public init(relayURL: URL, token: String, name: String) {
        self.relayURL = relayURL
        self.token = token
        self.name = name
    }
}

public struct AgentOptions: Sendable {
    public var registerTimeout: Duration = .seconds(10)
    public var keepaliveInterval: Duration = .seconds(30)
    public var keepaliveTimeout: Duration = .seconds(60)
    public var backoffBase: Duration = .seconds(1)
    public var backoffMax: Duration = .seconds(60)
    public var backoffJitter: Double = 0.2
    public var dialer: Handshake.Dialer?
    public var statusProbe: Handshake.StatusProbe?
    public var exec: ExecOptions = ExecOptions()
    public init() {}
    public static let `default` = AgentOptions()
}

public actor Agent {
    private let config: AgentConfig
    private let options: AgentOptions
    private var current: Session?
    private var state: RelayState = .stopped
    private var attached = false
    private var clients: Set<String> = []
    private var lastError: String?
    private var stopped = false

    public init(config: AgentConfig, options: AgentOptions = .default) {
        self.config = config
        self.options = options
    }

    public func status() -> AgentStatus {
        AgentStatus(state: state,
                    attachedCount: clients.isEmpty ? (attached ? 1 : 0) : clients.count,
                    lastError: lastError)
    }

    public func stop() async {
        stopped = true
        await current?.close()
    }

    public func run() async throws {
        var backoff = Backoff(base: options.backoffBase, max: options.backoffMax, jitter: options.backoffJitter)
        while !stopped {
            state = .connecting
            do {
                let (session, reg) = try await Handshake.connectAndRegister(
                    baseURL: config.relayURL, endpoint: "agent", token: config.token,
                    role: "agent", machineName: config.name,
                    handler: { [weak self] ch, open in
                        guard let self else { return }
                        try await self.route(ch, open: open)
                    },
                    dialer: options.dialer, statusProbe: options.statusProbe,
                    timeout: options.registerTimeout)
                current = session
                backoff.reset()
                attached = reg.attached
                clients.removeAll()
                state = .connected

                let keepalive = Task { [weak self] in
                    guard let self else { return }
                    if let error = await Keepalive.loop(
                        session: session,
                        interval: self.options.keepaliveInterval,
                        timeout: self.options.keepaliveTimeout) {
                        self.lastError = String(describing: error)
                        await session.close()
                    }
                }
                let events = Task { [weak self] in await self?.eventLoop(session) }
                await session.waitClosed()
                keepalive.cancel()
                await events.value
                current = nil
                clients.removeAll()
                attached = false
                if stopped { break }
                state = .reconnecting
                try await sleepBackoff(&backoff)
            } catch let error as HandshakeError {
                lastError = String(describing: error)
                switch error {
                case .unauthorized, .versionMismatch, .machineMismatch:
                    state = .stopped
                    throw error
                default:
                    if stopped { break }
                    state = .reconnecting
                    try await sleepBackoff(&backoff)
                }
            } catch is CancellationError {
                break
            } catch {
                if stopped { break }
                lastError = String(describing: error)
                state = .reconnecting
                try await sleepBackoff(&backoff)
            }
        }
        state = .stopped
    }

    private func sleepBackoff(_ backoff: inout Backoff) async throws {
        let total = backoff.next()
        var waited = Duration.zero
        while waited < total {
            if stopped { throw CancellationError() }
            let step = min(total - waited, .milliseconds(100))
            try await Task.sleep(for: step)
            waited += step
        }
    }

    private func eventLoop(_ session: Session) async {
        while true {
            switch await session.nextEvent(timeout: .seconds(86_400)) {
            case .event(let raw):
                guard let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
                      let type = object["type"] as? String else { continue }
                if type == "attach", let client = object["client"] as? String {
                    clients.insert(client)
                    attached = false
                } else if type == "detach", let client = object["client"] as? String {
                    clients.remove(client)
                    attached = false
                }
            case .timeout:
                continue
            case .closed:
                return
            }
        }
    }

    private func route(_ ch: Channel, open: Data) async throws {
        let payload = try OpenPayload(json: open)
        switch payload.type {
        case .exec:
            Task {
                await MCPServer(channel: ch, registry: .default(exec: options.exec)).serve()
                await ch.close()
            }
        case .tcpForward:
            guard let addr = payload.dialAddr else {
                await ch.close(reason: .rejected)
                Task { while (try? await ch.read()) != nil {} }
                return
            }
            Task { [weak self] in
                if let error = await Forward.run(channel: ch, dialAddr: addr) {
                    await self?.setError("tcp-forward: \(error)")
                }
            }
        }
    }

    private func setError(_ message: String) { lastError = message }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter AgentTests`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaAgent/Status.swift AdaCore/Sources/AdaAgent/Agent.swift \
  AdaCore/Sources/AdaAgent/MCP/ToolRegistry.swift AdaCore/Tests/AdaAgentTests/AgentTests.swift
git commit -m "feat(adacore): agent 重连循环与通道路由"
```

---

### Task 12: AdaClient 客户端角色

**Files:**
- Create: `AdaCore/Sources/AdaClient/Client.swift`
- Create: `AdaCore/Tests/AdaClientTests/ClientTests.swift`

**Interfaces:**
- Produces: `Client.connect(...)`、`openExec(machine:)`、`openForward(machine:dialAddr:)`、`close()`。

- [ ] **Step 1: 写失败测试**（PipeTransport + 假 relay：断言 `register` 的 `role=client`、OPEN payload 含 target）

```swift
import XCTest
@testable import AdaProtocol
@testable import AdaTransport
@testable import AdaClient
import TestSupport

final class ClientTests: XCTestCase {
    func testRegisterAndOpenExec() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = Session(transport: relayTr, role: .initiator, handler: nil)
        Task {
            switch await relay.nextEvent(timeout: .seconds(2)) {
            case .event(let data):
                let reg = try! JSONDecoder().decode(RegisterEvent.self, from: data)
                XCTAssertEqual(reg.role, "client")
                try! await relay.sendEvent(Data(
                    #"{"type":"registered","protoVersion":1,"attached":false}"#.utf8))
            default: XCTFail("未收到 register")
            }
        }
        let client = try await Client.connect(
            relayURL: URL(string: "https://relay.test")!, token: "tok",
            dialer: { _, _ in clientTr }, statusProbe: { _, _ in nil }, timeout: .seconds(2))
        let openTask = Task {
            switch await relay.nextEvent(timeout: .seconds(2)) {
            case .event(let data):
                let open = try! OpenPayload(json: data)
                XCTAssertEqual(open.type, .exec)
                XCTAssertEqual(open.target, "mac-mini")
            default: XCTFail("未收到 OPEN")
            }
        }
        let ch = try await client.openExec(machine: "mac-mini")
        _ = ch
        await openTask.value
        await client.close(); await relay.close()
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd AdaCore && swift test --filter ClientTests`
Expected: 编译失败。

- [ ] **Step 3: 实现**

```swift
import Foundation
import AdaProtocol
import AdaTransport

public final class Client {
    public let session: Session
    private init(session: Session) { self.session = session }

    public static func connect(relayURL: URL, token: String,
                               dialer: Handshake.Dialer? = nil,
                               statusProbe: Handshake.StatusProbe? = nil,
                               timeout: Duration = .seconds(10)) async throws -> Client {
        let (session, _) = try await Handshake.connectAndRegister(
            baseURL: relayURL, endpoint: "client", token: token,
            role: "client", machineName: "", handler: nil,
            dialer: dialer, statusProbe: statusProbe, timeout: timeout)
        return Client(session: session)
    }

    public func openExec(machine: String) async throws -> Channel {
        try await session.openChannel(try OpenPayload(type: .exec, target: machine).json())
    }

    public func openForward(machine: String, dialAddr: String) async throws -> Channel {
        try await session.openChannel(
            try OpenPayload(type: .tcpForward, target: machine, dialAddr: dialAddr).json())
    }

    public func close() async { await session.close() }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter ClientTests`
Expected: PASS。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaClient AdaCore/Tests/AdaClientTests
git commit -m "feat(adacore): client 角色通道 API"
```

---

### Task 13: `adacore-agent` 可执行入口

**Files:**
- Create: `AdaCore/Sources/adacore-agent/main.swift`

**Interfaces:**
- Consumes: `Agent`、`AgentConfig`。
- Produces: env 配置（`ADA_RELAY_URL`、`ADA_TOKEN`、`ADA_NAME`）的无 UI agent。

- [ ] **Step 1: 实现入口**

```swift
import Foundation
import AdaAgent

let env = ProcessInfo.processInfo.environment
guard let relay = env["ADA_RELAY_URL"], let url = URL(string: relay),
      let token = env["ADA_TOKEN"], !token.isEmpty,
      let name = env["ADA_NAME"], !name.isEmpty else {
    FileHandle.standardError.write(Data("缺少 ADA_RELAY_URL / ADA_TOKEN / ADA_NAME\n".utf8))
    exit(2)
}

let agent = Agent(config: AgentConfig(relayURL: url, token: token, name: name))
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
term.setEventHandler { Task { await agent.stop() } }
intr.setEventHandler { Task { await agent.stop() } }
term.resume()
intr.resume()

do {
    try await agent.run()
} catch {
    FileHandle.standardError.write(Data("agent 退出: \(error)\n".utf8))
    exit(1)
}
```

- [ ] **Step 2: 构建验证**

Run: `cd AdaCore && swift build --product adacore-agent`
Expected: 构建成功。

- [ ] **Step 3: 提交**

```bash
git add AdaCore/Sources/adacore-agent/main.swift
git commit -m "feat(adacore): adacore-agent 可执行入口"
```

---

### Task 14: Go↔Swift 互操作测试

**Files:**
- Create: `relay/swift_interop_test.go`
- Create: `scripts/interop.sh`
- Modify: `README.md`（开发章节）

- [ ] **Step 1: 写互操作测试**

```go
//go:build interop && darwin

package main

// Go relay ↔ Swift agent：构建 Swift 包、拉起 adacore-agent 子进程，
// 用现有 Go MCP 客户端黑盒断言 exec/文件/转发。
// 运行：go test -tags interop ./relay -run TestSwiftInterop -v

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

var swiftBuildOnce sync.Once
var swiftAgentPath string
var swiftBuildErr error

func buildSwiftAgent(t *testing.T) string {
	t.Helper()
	swiftBuildOnce.Do(func() {
		swift, err := exec.LookPath("swift")
		if err != nil {
			swiftBuildErr = fmt.Errorf("swift 不可用: %w", err)
			return
		}
		root := repoRoot(t)
		build := exec.Command(swift, "build", "--package-path", filepath.Join(root, "AdaCore"),
			"-c", "debug", "--product", "adacore-agent")
		build.Dir = root
		if out, err := build.CombinedOutput(); err != nil {
			swiftBuildErr = fmt.Errorf("swift build 失败: %v\n%s", err, out)
			return
		}
		show := exec.Command(swift, "build", "--package-path", filepath.Join(root, "AdaCore"),
			"-c", "debug", "--show-bin-path")
		out, err := show.Output()
		if err != nil {
			swiftBuildErr = err
			return
		}
		swiftAgentPath = filepath.Join(strings.TrimSpace(string(out)), "adacore-agent")
	})
	if swiftBuildErr != nil {
		t.Skip(swiftBuildErr)
	}
	return swiftAgentPath
}

func repoRoot(t *testing.T) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "go.mod")); err == nil {
			return dir
		}
		next := filepath.Dir(dir)
		if next == dir {
			t.Fatal("找不到 go.mod")
		}
		dir = next
	}
}

func startSwiftAgent(t *testing.T, r *testRelay) {
	t.Helper()
	path := buildSwiftAgent(t)
	cmd := exec.Command(path)
	cmd.Env = append(os.Environ(),
		"ADA_RELAY_URL="+r.wsURL,
		"ADA_TOKEN="+testMachineToken,
		"ADA_NAME="+testMachineName,
	)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatalf("启动 Swift agent: %v", err)
	}
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	})
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		if m := r.srv.reg.Machine(testMachineName); m != nil {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatal("Swift agent 未在期限内注册")
}

// awaitResponseAllowError 读取响应，允许 error 字段（超时用例需要）。
func awaitResponseAllowError(t *testing.T, m *mcpConn, id int, out map[string]string) map[string]any {
	t.Helper()
	timeout := time.After(10 * time.Second)
	for {
		select {
		case msg, ok := <-m.msgs:
			if !ok {
				t.Fatalf("等待响应 id=%d 前通道终结", id)
			}
			if msg["id"] == nil {
				m.collectNotification(msg, out)
				continue
			}
			if int(msg["id"].(float64)) == id {
				return msg
			}
		case <-timeout:
			t.Fatalf("等待响应 id=%d 超时", id)
		}
	}
}

func TestSwiftInterop(t *testing.T) {
	r := startRelay(t, nil)
	startSwiftAgent(t, r)

	client := dialClient(t, r)
	ch, err := client.OpenChannel([]byte(`{"type":"exec","target":"` + testMachineName + `"}`))
	if err != nil {
		t.Fatal(err)
	}
	m := dialMCP(t, ch)
	m.initialize(1)

	// exec：中文 + 退出码 + 流式输出
	m.send(2, "tools/call", map[string]any{
		"name": "exec",
		"arguments": map[string]any{"command": "printf", "args": []string{"中文测试"}},
	})
	out := map[string]string{}
	resp := m.awaitResponse(2, out)
	result := resp["result"].(map[string]any)
	if result["exitCode"].(float64) != 0 || result["truncated"].(bool) {
		t.Fatalf("exec result = %v", result)
	}
	if out["stdout"] != "中文测试" {
		t.Fatalf("stdout = %q", out["stdout"])
	}

	// 文件往返
	path := filepath.Join(t.TempDir(), "ada-interop.txt")
	payload := []byte("interop-文件")
	b64 := base64.StdEncoding.EncodeToString(payload)
	m.send(3, "tools/call", map[string]any{
		"name": "file_write", "arguments": map[string]any{"path": path, "data": b64},
	})
	m.awaitResponse(3, map[string]string{})
	m.send(4, "tools/call", map[string]any{
		"name": "file_read", "arguments": map[string]any{"path": path},
	})
	readResp := m.awaitResponse(4, map[string]string{})
	if readResp["result"].(map[string]any)["data"] != b64 {
		t.Fatalf("file_read data = %v", readResp["result"])
	}

	// 大输出（> 256 KiB 初始窗口）
	m.send(5, "tools/call", map[string]any{
		"name": "exec",
		"arguments": map[string]any{"command": "sh", "args": []string{"-c", "yes A | head -c 1048576"}},
	})
	bigOut := map[string]string{}
	m.awaitResponse(5, bigOut)
	if len(bigOut["stdout"]) != 1<<20 {
		t.Fatalf("大输出长度 = %d, want %d", len(bigOut["stdout"]), 1<<20)
	}

	// tcp-forward
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		buf := make([]byte, 1024)
		n, _ := c.Read(buf)
		_, _ = c.Write(buf[:n])
	}()
	fwdOpen, _ := json.Marshal(map[string]string{
		"type": "tcp-forward", "target": testMachineName, "dialAddr": ln.Addr().String(),
	})
	fwd, err := client.OpenChannel(fwdOpen)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fwd.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 4)
	if _, err := io.ReadFull(fwd, buf); err != nil {
		t.Fatalf("转发读: %v", err)
	}
	if string(buf) != "ping" {
		t.Fatalf("转发回显 = %q", buf)
	}
	_ = fwd.Close()

	// 超时杀树
	m.send(6, "tools/call", map[string]any{
		"name": "exec",
		"arguments": map[string]any{
			"command": "sh", "args": []string{"-c", "sleep 30783 & wait"}, "timeoutMs": 300,
		},
	})
	timeoutResp := awaitResponseAllowError(t, m, 6, map[string]string{})
	errObj := timeoutResp["error"].(map[string]any)
	if errObj["code"].(float64) != -32001 {
		t.Fatalf("超时错误 = %v", errObj)
	}
	time.Sleep(300 * time.Millisecond)
	if ps, _ := exec.Command("ps", "-eo", "pid=,command=").Output(); strings.Contains(string(ps), "sleep 30783") {
		t.Fatalf("超时后残留子进程")
	}
}
```

- [ ] **Step 2: 运行互操作测试**

Run: `go test -tags interop ./relay -run TestSwiftInterop -v`
Expected: PASS（首次含 `swift build`，约 30–60s）。

- [ ] **Step 3: 一键脚本**

`scripts/interop.sh`：

```bash
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
echo "== swift test =="
(cd AdaCore && swift test)
echo "== go interop =="
go test -tags interop ./relay -run TestSwiftInterop -v
```

`chmod +x scripts/interop.sh`。

- [ ] **Step 4: README 补充**

```markdown
### Swift 核心（AdaCore）

    cd AdaCore && swift test
    swift build --product adacore-agent

互操作测试（macOS，需 Swift 6 工具链）：

    go test -tags interop ./relay -run TestSwiftInterop -v
```

- [ ] **Step 5: 提交**

```bash
git add relay/swift_interop_test.go scripts/interop.sh README.md
git commit -m "test(interop): Go relay ↔ Swift agent 端到端互操作"
```

---

### Task 15: 全量验证与收尾

**Files:**
- Modify: `README.md`（进度行）
- Modify: `docs/superpowers/specs/2026-10-16-ada-vinci-design.md`（仅标记 P3 完成，不改协议）

- [ ] **Step 1: 跑全部验证**

```bash
cd AdaCore && swift test
cd .. && gofmt -l . && go vet ./... && GOOS=windows GOARCH=amd64 go vet ./... \
  && GOOS=linux GOARCH=amd64 go vet ./... && go test -race -count=1 ./... \
  && go test -tags interop ./relay -run TestSwiftInterop -v
```

Expected: 全绿；`gofmt -l` 无输出。

- [ ] **Step 2: 更新 README 进度行**

```markdown
- 进度：P0 ✓（协议 + Go 帧库）、P1 ✓（中继 ada-relay，已部署 relay.zaowu.team）、P2 代码完成（真机验收暂缓）、P3 ✓（AdaCore Swift：帧/通道/wss/agent 核心 + Go↔Swift 互操作）
```

- [ ] **Step 3: 提交**

```bash
git add README.md docs/superpowers/specs/2026-10-16-ada-vinci-design.md
git commit -m "docs: P3 AdaCore 与互操作测试完成"
```

---

## Self-Review

**Spec coverage：**
- 帧格式/上限/大端/未知 kind → Task 1；控制事件/注册 → Task 2/5/11；流控/半关闭/原因码 → Task 3/4；心跳 30s/90s → Task 5/11；MCP 流式输出 → Task 6/7；exec 超时/截断 → Task 8；文件契约 → Task 9；tcp-forward 收尾 → Task 10；client 通道 API → Task 12；互操作 e2e（exec/文件/转发）→ Task 14。
- 设计 §4.4 的 AdaCore 模块（帧/传输/agent/client）→ 全部覆盖；P3 明确不做的三项工具与两个 app 已在范围说明中列出。

**Placeholder scan：** 无 TBD/TODO；Task 9 的测试辅助在代码块后给出了具体改法（删 `dummyChannel`、用 `makeMCPChannel` 构造上下文）；Task 14 的 `awaitResponseAllowError` 已给出完整实现。

**Type consistency：** `Session`/`Channel` 方法在各任务中一致（`openChannel`/`sendEvent`/`nextEvent`/`ping`/`waitClosed`/`close`、`write`/`read`/`close(reason:)`/`closeRecv`/`deliver`/`addCredit`/`kill`）；`Handshake.connectAndRegister` 参数在 Task 5/11/12 一致；`ToolRegistry.default(exec:)` 在 Task 11 定义、Task 11 使用；`ExecOptions` 在 Task 7 定义、Task 11 引用。

**依赖顺序：** 协议（1-4）→ 传输（5）→ MCP（6）→ exec（7-8）→ 文件（9）→ 转发（10）→ Agent（11）→ Client（12）→ 入口（13）→ 互操作（14）→ 收尾（15）。每个任务结束时仓库可编译、测试可运行。
