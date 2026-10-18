# P4：AdaAgent.app（macOS 远端 agent）Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 P3 `AdaCore` 之上补齐 macOS agent 所需的系统工具、流量与日志，并交付 SwiftUI 菜单栏应用 `AdaAgent.app`（两状态、机器名、流量、日志、App Nap 禁用、ad-hoc 签名）。

**Architecture:** 复用 `AdaCore` 的 `Agent` 核心（协议/传输/exec/文件/转发），在 `AdaTransport` 增加流量计数包装，在 `AdaAgent` 增加日志环形队列与三个系统工具；新建 `agent/macos` XcodeGen 工程：`AdaAgentUI` 静态库（配置、状态格式化、ViewModel、SwiftUI 面板）+ `AdaAgentApp` 应用（`MenuBarExtra`、AppDelegate）。构建脚本用 xcodebuild + ad-hoc 签名，仓库根 `ada-vinci.xcworkspace` 聚合 P4（P5 后续加入）。

**Tech Stack:** Swift 6.4 / Xcode 27.1、SwiftUI + AppKit、XcodeGen（本机已装）、SwiftPM `AdaCore`、Foundation/Darwin；macOS 14+。

## Global Constraints

- 最低 **macOS 14**；仅原生 SwiftUI/AppKit/Foundation，无第三方运行时依赖。
- 沿用 protocol.md v1（冻结）：**零线协议改动**；token 只存在于配置文件与 `Authorization: Bearer`，不得出现在日志、UI、错误消息。
- 应用形态：`LSUIElement=true` 菜单栏常驻（`MenuBarExtra`），面板显示「中转连接」「本地接入」两状态 + 机器名 + 流量 + 日志；关闭面板不退出，面板内「退出」按钮终止。
- 禁用 **App Nap**（`ProcessInfo.beginActivity(options: [.userInitiated], ...)`，进程生命周期内持有 token）。
- 签名：**ad-hoc**（`CODE_SIGN_IDENTITY="-"`），不公证；不启用 App Sandbox / Hardened Runtime。
- 配置：`~/Library/Application Support/AdaAgent/config.json`（JSON，字段 `relayURL`/`token`/`name`；文件建议 600）。缺失/非法时 UI 明确报错并显示路径，不自动重试配置。
- 系统工具契约（protocol.md §10.1）与 Go `internal/execengine/tools_sys.go` 一致：`process_list` → `{"processes":[{pid,name,cpu,memBytes}]}`；`process_kill` → `{"killed":true}`，不存在 → -32003、权限失败 → -32603、pid<=0 → -32602；`system_info` → `{os:"macos",arch,hostname,loadAvg?,uptimeSec}`。
- 流量/日志为本地 UI 功能，不改变线上消息。
- 所有新代码 TDD：先失败测试 → 最小实现 → 通过 → 提交；提交信息沿用仓库中文风格。
- 构建/测试命令统一从仓库根执行；XcodeGen 已安装（`/opt/homebrew/bin/xcodegen`）。

---

## 文件结构

```
AdaCore/
  Sources/AdaTransport/Traffic.swift          # TrafficStats + CountingTransport
  Sources/AdaTransport/Handshake.swift        # 修改：公开 defaultDialer
  Sources/AdaAgent/Status.swift               # 修改：bytesIn/bytesOut
  Sources/AdaAgent/Agent.swift                # 修改：包装 dialer、日志、状态
  Sources/AdaAgent/LogQueue.swift             # 日志环形队列
  Sources/AdaAgent/Tools/SysTools.swift       # 三个系统工具 + SystemCollector
  Sources/AdaAgent/MCP/ToolRegistry.swift     # 修改：default 纳入系统工具
  Tests/AdaTransportTests/TrafficTests.swift
  Tests/AdaAgentTests/LogQueueTests.swift
  Tests/AdaAgentTests/SysToolsTests.swift
  Tests/AdaAgentTests/AgentTests.swift        # 修改：流量/日志断言
agent/macos/
  project.yml                                 # XcodeGen
  Sources/AdaAgentUI/
    Config.swift
    StatusFormat.swift
    AgentViewModel.swift
    StatusPanelView.swift
  Sources/AdaAgentApp/
    AdaAgentApp.swift
    AppDelegate.swift
    Info.plist
  Tests/AdaAgentUITests/
    ConfigTests.swift
    StatusFormatTests.swift
  AdaAgent.xcodeproj                          # xcodegen generate 生成（提交）
ada-vinci.xcworkspace/contents.xcworkspacedata
scripts/
  build-macos-agent.sh
  manual-probe/main.go                        # 手工验收用 MCP 客户端（复用 P3 探针逻辑）
README.md                                     # 修改：macOS agent 构建/配置/验收
```

**P4 不做（留给 P5）：** AdaLocal.app、MCP stdio 桥、NWListener 端口转发、登录项、公证、自动更新。

---

### Task 1: 流量统计（AdaCore）

**Files:**
- Create: `AdaCore/Sources/AdaTransport/Traffic.swift`
- Modify: `AdaCore/Sources/AdaTransport/Handshake.swift`（公开 defaultDialer）
- Modify: `AdaCore/Sources/AdaAgent/Status.swift`
- Modify: `AdaCore/Sources/AdaAgent/Agent.swift`
- Create: `AdaCore/Tests/AdaTransportTests/TrafficTests.swift`
- Modify: `AdaCore/Tests/AdaAgentTests/AgentTests.swift`（流量断言）

**Interfaces:**
- Produces: `TrafficStats`（actor，`snapshot() -> (Int64, Int64)`）、`CountingTransport`、`Handshake.defaultDialer`、`AgentStatus.bytesIn/bytesOut`、`Agent.status()` 读取累计流量。

- [ ] **Step 1: 写失败测试**

`AdaCore/Tests/AdaTransportTests/TrafficTests.swift`：

```swift
import XCTest
@testable import AdaTransport
@testable import AdaProtocol
import TestSupport

final class TrafficTests: XCTestCase {
    func testCountsSuccessfulSendAndReceive() async throws {
        let (a, b) = await PipeTransport.pair()
        let stats = TrafficStats()
        let counting = CountingTransport(a, stats: stats)

        try await counting.send(Data(repeating: 0x41, count: 10))
        _ = try await b.receive()
        try await b.send(Data(repeating: 0x42, count: 7))
        let received = try await counting.receive()

        XCTAssertEqual(received.count, 7)
        let (bytesIn, bytesOut) = await stats.snapshot()
        XCTAssertEqual(bytesIn, 7)
        XCTAssertEqual(bytesOut, 10)
    }
}
```

在 `AgentTests.testConnectAttachDetachAndReconnect` 中，收到 attach 后追加：

```swift
let traffic = await agent.status()
XCTAssertGreaterThan(traffic.bytesIn, 0, "注册/事件帧应计入下行流量")
XCTAssertGreaterThan(traffic.bytesOut, 0, "register 帧应计入上行流量")
```

- [ ] **Step 2: 运行测试确认失败**

Run: `cd AdaCore && swift test --filter TrafficTests && swift test --filter AgentTests`
Expected: 编译失败（`TrafficStats`/`CountingTransport` 不存在；`bytesIn` 不存在）。

- [ ] **Step 3: 实现**

`AdaCore/Sources/AdaTransport/Traffic.swift`：

```swift
import Foundation
import AdaProtocol

public actor TrafficStats {
    public private(set) var bytesIn: Int64 = 0
    public private(set) var bytesOut: Int64 = 0

    public init() {}

    public func addIn(_ count: Int) { bytesIn += Int64(count) }
    public func addOut(_ count: Int) { bytesOut += Int64(count) }
    public func snapshot() -> (Int64, Int64) { (bytesIn, bytesOut) }
}

public final class CountingTransport: Transport, @unchecked Sendable {
    private let inner: Transport
    private let stats: TrafficStats

    public init(_ inner: Transport, stats: TrafficStats) {
        self.inner = inner
        self.stats = stats
    }

    public func send(_ data: Data) async throws {
        try await inner.send(data)
        await stats.addOut(data.count)
    }

    public func receive() async throws -> Data {
        let data = try await inner.receive()
        await stats.addIn(data.count)
        return data
    }

    public func close() async { await inner.close() }
}
```

`Handshake.swift` 增加并复用默认 dialer：

```swift
    public static let defaultDialer: Dialer = { url, headers in
        WSTransport(url: url, headers: headers)
    }
```

并把 `connectAndRegister` 中的默认闭包替换为 `(dialer ?? Handshake.defaultDialer)(url, headers)`。

`Status.swift`：

```swift
public struct AgentStatus: Sendable, Equatable {
    public var state: RelayState
    public var attachedCount: Int
    public var lastError: String?
    public var bytesIn: Int64
    public var bytesOut: Int64

    public init(state: RelayState, attachedCount: Int = 0, lastError: String? = nil,
                bytesIn: Int64 = 0, bytesOut: Int64 = 0) {
        self.state = state
        self.attachedCount = attachedCount
        self.lastError = lastError
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
    }
}
```

`Agent.swift`：

```swift
    private let traffic = TrafficStats()

    public func status() async -> AgentStatus {
        let (bytesIn, bytesOut) = await traffic.snapshot()
        return AgentStatus(state: state,
                           attachedCount: clients.isEmpty ? (attached ? 1 : 0) : clients.count,
                           lastError: lastError,
                           bytesIn: bytesIn,
                           bytesOut: bytesOut)
    }
```

在 `run()` 内构造包装 dialer 并传给握手：

```swift
                let baseDialer = options.dialer ?? Handshake.defaultDialer
                let dialer: Handshake.Dialer = { [traffic] url, headers in
                    let inner = try await baseDialer(url, headers)
                    return CountingTransport(inner, stats: traffic)
                }
                let (session, reg) = try await Handshake.connectAndRegister(
                    ...,
                    dialer: dialer, statusProbe: options.statusProbe,
                    ...)
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter TrafficTests && swift test --filter AgentTests && swift test`
Expected: 全部 PASS。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaTransport/Traffic.swift AdaCore/Sources/AdaTransport/Handshake.swift \
  AdaCore/Sources/AdaAgent/Status.swift AdaCore/Sources/AdaAgent/Agent.swift \
  AdaCore/Tests/AdaTransportTests/TrafficTests.swift AdaCore/Tests/AdaAgentTests/AgentTests.swift
git commit -m "feat(adacore): 流量统计与 AgentStatus 扩展"
```

---

### Task 2: 日志环形队列（AdaCore）

**Files:**
- Create: `AdaCore/Sources/AdaAgent/LogQueue.swift`
- Modify: `AdaCore/Sources/AdaAgent/Agent.swift`
- Create: `AdaCore/Tests/AdaAgentTests/LogQueueTests.swift`
- Modify: `AdaCore/Tests/AdaAgentTests/AgentTests.swift`（日志断言）

**Interfaces:**
- Produces: `LogQueue(capacity:)`（线程安全、保留最近 N 条）、`Agent.logs`（nonisolated）、状态/连接/接入/错误日志。

- [ ] **Step 1: 写失败测试**

`LogQueueTests.swift`：

```swift
import XCTest
@testable import AdaAgent

final class LogQueueTests: XCTestCase {
    func testKeepsOnlyLatestCapacityInOrder() {
        let q = LogQueue(capacity: 3)
        q.append("a"); q.append("b"); q.append("c"); q.append("d")
        XCTAssertEqual(q.snapshot(), ["b", "c", "d"])
    }

    func testConcurrentAppendsAreSafe() async {
        let q = LogQueue(capacity: 2000)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<100 {
                group.addTask { for j in 0..<10 { q.append("\(i)-\(j)") } }
            }
        }
        XCTAssertEqual(q.snapshot().count, 1000)
    }
}
```

在 `AgentTests` 的连接成功断言后追加：

```swift
let logs = agent.logs.snapshot()
XCTAssertTrue(logs.contains { $0.contains("已连接 relay") }, "应记录连接成功日志: \(logs)")
```

- [ ] **Step 2: 运行确认失败**

Run: `cd AdaCore && swift test --filter LogQueueTests`
Expected: 编译失败（`LogQueue` 不存在）。

- [ ] **Step 3: 实现**

`LogQueue.swift`：

```swift
import Foundation

public final class LogQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var items: [String] = []

    public init(capacity: Int = 1000) {
        self.capacity = max(1, capacity)
    }

    public func append(_ line: String) {
        lock.lock()
        items.append(line)
        if items.count > capacity {
            items.removeFirst(items.count - capacity)
        }
        lock.unlock()
    }

    public func snapshot() -> [String] {
        lock.lock()
        let copy = items
        lock.unlock()
        return copy
    }
}
```

`Agent.swift`：

```swift
    public nonisolated let logs = LogQueue()

    private func setState(_ newState: RelayState) {
        guard state != newState else { return }
        state = newState
        logs.append("状态: \(stateLabel(newState))")
    }

    private func stateLabel(_ s: RelayState) -> String {
        switch s {
        case .connecting: "连接中"
        case .connected: "已连接"
        case .reconnecting: "重连中"
        case .stopped: "已停止"
        }
    }

    private func setError(_ message: String) {
        lastError = message
        logs.append("错误: \(message)")
    }
```

- 把 `run()` 中所有 `state = ...` 改为 `setState(...)`（connecting/connected/reconnecting/stopped）。
- 注册成功后：`logs.append("已连接 relay，机器名 \(config.name)")`。
- `await session.waitClosed()` 之后：`logs.append("会话断开")`。
- `eventLoop` 的 attach/detach 分支：`logs.append("客户端接入: \(client)")` / `logs.append("客户端断开: \(client)")`。
- tcp-forward 失败已有 `setError("tcp-forward: ...")`，会自动入日志。

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter LogQueueTests && swift test --filter AgentTests && swift test`
Expected: 全部 PASS。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaAgent/LogQueue.swift AdaCore/Sources/AdaAgent/Agent.swift \
  AdaCore/Tests/AdaAgentTests/LogQueueTests.swift AdaCore/Tests/AdaAgentTests/AgentTests.swift
git commit -m "feat(adacore): 日志环形队列与 Agent 日志"
```

---

### Task 3: 系统工具（process_list / process_kill / system_info）

**Files:**
- Create: `AdaCore/Sources/AdaAgent/Tools/SysTools.swift`
- Modify: `AdaCore/Sources/AdaAgent/MCP/ToolRegistry.swift`
- Create: `AdaCore/Tests/AdaAgentTests/SysToolsTests.swift`

**Interfaces:**
- Produces: `ProcessEntry`、`SystemInfoEntry`、`SystemToolError`、`SystemCollector` 协议、`DarwinSystemCollector`、`registerSystemTools(_:collector:)`；`ToolRegistry.default` 自动注册三工具。

- [ ] **Step 1: 写失败测试**

`SysToolsTests.swift`：

```swift
import XCTest
@testable import AdaAgent

final class FakeCollector: SystemCollector, @unchecked Sendable {
    var processes: [ProcessEntry] = [ProcessEntry(pid: 42, name: "demo", cpu: 1.5, memBytes: 2048)]
    var info = SystemInfoEntry(os: "macos", arch: "arm64", hostname: "test-host",
                               loadAvg: [0.1, 0.2, 0.3], uptimeSec: 123)
    var killError: Error?

    func listProcesses() async throws -> [ProcessEntry] { processes }
    func killProcess(pid: Int32) async throws { if let killError { throw killError } }
    func systemInfo() async throws -> SystemInfoEntry { info }
}

final class SysToolsTests: XCTestCase {
    private func call(_ tool: String, _ args: [String: Any], collector: SystemCollector) async throws -> [String: Any] {
        var registry = ToolRegistry()
        registerSystemTools(&registry, collector: collector)
        guard let t = registry.tool(named: tool) else { throw RPCError(code: -32602, message: "no tool") }
        let (_, ch) = try await makeMCPChannel(registry: ToolRegistry())
        let context = ToolContext(channel: ch, notifications: NDJSONWriter(channel: ch))
        return try await t.run(try JSONSerialization.data(withJSONObject: args), context)
    }

    func testProcessListShape() async throws {
        let result = try await call("process_list", [:], collector: FakeCollector())
        let procs = result["processes"] as! [[String: Any]]
        XCTAssertEqual(procs[0]["pid"] as? Int, 42)
        XCTAssertEqual(procs[0]["name"] as? String, "demo")
        XCTAssertEqual(procs[0]["cpu"] as? Double, 1.5)
        XCTAssertEqual(procs[0]["memBytes"] as? Int, 2048)
    }

    func testProcessKillErrors() async throws {
        let ok = FakeCollector()
        let killed = try await call("process_kill", ["pid": 42], collector: ok)
        XCTAssertEqual(killed["killed"] as? Bool, true)

        let missing = FakeCollector()
        missing.killError = SystemToolError.notFound
        do {
            _ = try await call("process_kill", ["pid": 42], collector: missing)
            XCTFail("应 -32003")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32003) }

        do {
            _ = try await call("process_kill", ["pid": 0], collector: ok)
            XCTFail("应 -32602")
        } catch let e as RPCError { XCTAssertEqual(e.code, -32602) }
    }

    func testSystemInfoShape() async throws {
        let result = try await call("system_info", [:], collector: FakeCollector())
        XCTAssertEqual(result["os"] as? String, "macos")
        XCTAssertEqual(result["arch"] as? String, "arm64")
        XCTAssertEqual(result["hostname"] as? String, "test-host")
        XCTAssertEqual((result["loadAvg"] as? [Double])?.count, 3)
        XCTAssertEqual(result["uptimeSec"] as? Int, 123)
    }

    func testDarwinCollectorRealProcess() async throws {
        let collector = DarwinSystemCollector()
        let procs = try await collector.listProcesses()
        XCTAssertTrue(procs.contains { $0.pid == getpid() }, "进程列表应包含当前进程")
        let info = try await collector.systemInfo()
        XCTAssertEqual(info.os, "macos")
        XCTAssertFalse(info.hostname.isEmpty)
        XCTAssertGreaterThan(info.uptimeSec, 0)

        let sleep = Process()
        sleep.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleep.arguments = ["30"]
        try sleep.run()
        defer { if sleep.isRunning { sleep.terminate() } }
        try await collector.killProcess(pid: sleep.processIdentifier)
        sleep.waitUntilExit()
        XCTAssertFalse(sleep.isRunning)
        do {
            try await collector.killProcess(pid: sleep.processIdentifier)
            XCTFail("已结束 pid 应报 notFound")
        } catch SystemToolError.notFound {
        }
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd AdaCore && swift test --filter SysToolsTests`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`SysTools.swift`：

```swift
import Foundation
import Darwin
import AdaProtocol

public struct ProcessEntry: Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let cpu: Double
    public let memBytes: Int64
    public init(pid: Int32, name: String, cpu: Double, memBytes: Int64) {
        self.pid = pid; self.name = name; self.cpu = cpu; self.memBytes = memBytes
    }
}

public struct SystemInfoEntry: Sendable, Equatable {
    public let os: String
    public let arch: String
    public let hostname: String
    public let loadAvg: [Double]?
    public let uptimeSec: Int
    public init(os: String, arch: String, hostname: String, loadAvg: [Double]?, uptimeSec: Int) {
        self.os = os; self.arch = arch; self.hostname = hostname
        self.loadAvg = loadAvg; self.uptimeSec = uptimeSec
    }
}

public enum SystemToolError: Error, Equatable {
    case notFound
    case posix(Int32)
}

public protocol SystemCollector: Sendable {
    func listProcesses() async throws -> [ProcessEntry]
    func killProcess(pid: Int32) async throws
    func systemInfo() async throws -> SystemInfoEntry
}

public final class DarwinSystemCollector: SystemCollector, @unchecked Sendable {
    public init() {}

    public func listProcesses() async throws -> [ProcessEntry] {
        let output = try runPS()
        var entries: [ProcessEntry] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count == 4,
                  let pid = Int32(fields[0]),
                  let cpu = Double(fields[1]),
                  let rssKB = Int64(fields[2]) else { continue }
            let name = (String(fields[3]) as NSString).lastPathComponent
            entries.append(ProcessEntry(pid: pid, name: name, cpu: cpu, memBytes: rssKB * 1024))
        }
        return entries.sorted { $0.pid < $1.pid }
    }

    public func killProcess(pid: Int32) async throws {
        if kill(pid, SIGKILL) == 0 { return }
        switch errno {
        case ESRCH: throw SystemToolError.notFound
        case EPERM: throw SystemToolError.posix(EPERM)
        default: throw SystemToolError.posix(errno)
        }
    }

    public func systemInfo() async throws -> SystemInfoEntry {
        var host = [CChar](repeating: 0, count: 256)
        gethostname(&host, host.count)
        let hostname = String(cString: host)
        var loads = [Double](repeating: 0, count: 3)
        let loadCount = loads.withUnsafeMutableBufferPointer { buffer in
            getloadavg(buffer.baseAddress, 3)
        }
        let loadAvg: [Double]? = loadCount == 3 ? loads : nil
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return SystemInfoEntry(
            os: "macos",
            arch: arch,
            hostname: hostname,
            loadAvg: loadAvg,
            uptimeSec: Int(ProcessInfo.processInfo.systemUptime))
    }

    private func runPS() throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,pcpu=,rss=,comm="]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        do { try process.run() } catch {
            throw SystemToolError.posix(ECHILD)
        }
        // 先读到 EOF 再 wait，避免 64 KiB 管道缓冲写满导致死锁。
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SystemToolError.posix(process.terminationStatus)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

public func registerSystemTools(_ registry: inout ToolRegistry,
                                collector: SystemCollector = DarwinSystemCollector()) {
    registry.register(Tool(
        name: "process_list",
        description: "进程列表（pid/name/cpu%/RSS）",
        schemaJSON: #"{"type":"object","properties":{}}"#
    ) { _, _ in
        do {
            let entries = try await collector.listProcesses()
            return ["processes": entries.map { entry -> [String: Any] in
                ["pid": Int(entry.pid), "name": entry.name,
                 "cpu": entry.cpu, "memBytes": Int(entry.memBytes)]
            }]
        } catch {
            throw RPCError(code: -32603, message: "采集失败: \(error)")
        }
    })

    registry.register(Tool(
        name: "process_kill",
        description: "结束进程（单 PID，非树）",
        schemaJSON: #"{"type":"object","required":["pid"],"properties":{"pid":{"type":"integer"}}}"#
    ) { args, _ in
        let object = ((try? JSONSerialization.jsonObject(with: args)) as? [String: Any]) ?? [:]
        guard let pid = (object["pid"] as? NSNumber)?.int32Value, pid > 0 else {
            throw RPCError(code: -32602, message: "pid 必填且为正")
        }
        do {
            try await collector.killProcess(pid: pid)
            return ["killed": true]
        } catch SystemToolError.notFound {
            throw RPCError(code: -32003, message: "进程不存在")
        } catch {
            throw RPCError(code: -32603, message: "结束进程失败: \(error)")
        }
    })

    registry.register(Tool(
        name: "system_info",
        description: "系统信息",
        schemaJSON: #"{"type":"object","properties":{}}"#
    ) { _, _ in
        do {
            let info = try await collector.systemInfo()
            var result: [String: Any] = [
                "os": info.os, "arch": info.arch,
                "hostname": info.hostname, "uptimeSec": info.uptimeSec,
            ]
            if let loadAvg = info.loadAvg { result["loadAvg"] = loadAvg }
            return result
        } catch {
            throw RPCError(code: -32603, message: "采集失败: \(error)")
        }
    })
}
```

`ToolRegistry.default` 追加：

```swift
        registerSystemTools(&registry)
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd AdaCore && swift test --filter SysToolsTests && swift test`
Expected: 全部 PASS。

- [ ] **Step 5: 提交**

```bash
git add AdaCore/Sources/AdaAgent/Tools/SysTools.swift AdaCore/Sources/AdaAgent/MCP/ToolRegistry.swift \
  AdaCore/Tests/AdaAgentTests/SysToolsTests.swift
git commit -m "feat(adacore): process/system 三工具（Darwin）"
```

---

### Task 4: macOS 工程骨架（XcodeGen + workspace + 构建脚本）

**Files:**
- Create: `agent/macos/project.yml`
- Create: `agent/macos/Sources/AdaAgentUI/Placeholder.swift`
- Create: `agent/macos/Sources/AdaAgentApp/AdaAgentApp.swift`
- Create: `agent/macos/Sources/AdaAgentApp/Info.plist`
- Create: `ada-vinci.xcworkspace/contents.xcworkspacedata`
- Create: `scripts/build-macos-agent.sh`
- Modify: `.gitignore`（追加 `build/`；`AdaAgent.xcodeproj` 需要提交，不忽略）

**Interfaces:**
- Produces: `AdaAgentUI` 静态库 target、`AdaAgentApp` 应用 target、`AdaAgent.xcodeproj`。（测试 target 在 Task 5 引入，避免提交无断言的占位测试。）

- [ ] **Step 1: 建工程定义**

`agent/macos/project.yml`：

```yaml
name: AdaAgent
options:
  bundleIdPrefix: com.ada-vinci
  deploymentTarget:
    macOS: "14.0"
packages:
  AdaCore:
    path: ../../AdaCore
settings:
  base:
    SWIFT_VERSION: "5.0"
    MACOSX_DEPLOYMENT_TARGET: "14.0"
    CODE_SIGN_STYLE: Manual
    CODE_SIGN_IDENTITY: "-"
    PROVISIONING_PROFILE_SPECIFIER: ""
targets:
  AdaAgentUI:
    type: library.static
    platform: macOS
    sources:
      - path: Sources/AdaAgentUI
    dependencies:
      - package: AdaCore
        product: AdaAgent
      - package: AdaCore
        product: AdaTransport
    settings:
      base:
        PRODUCT_MODULE_NAME: AdaAgentUI
        PRODUCT_BUNDLE_IDENTIFIER: com.ada-vinci.AdaAgentUI
  AdaAgentApp:
    type: application
    platform: macOS
    sources:
      - path: Sources/AdaAgentApp
        excludes:
          - Info.plist
    dependencies:
      - target: AdaAgentUI
      - package: AdaCore
        product: AdaAgent
      - package: AdaCore
        product: AdaTransport
    settings:
      base:
        PRODUCT_NAME: AdaAgent
        PRODUCT_MODULE_NAME: AdaAgentApp
        PRODUCT_BUNDLE_IDENTIFIER: com.ada-vinci.AdaAgent
        INFOPLIST_FILE: Sources/AdaAgentApp/Info.plist
        GENERATE_INFOPLIST_FILE: NO
        ENABLE_APP_SANDBOX: NO
        ENABLE_HARDENED_RUNTIME: NO
schemes:
  AdaAgentApp:
    build:
      targets:
        AdaAgentApp: all
    test:
      targets: []
```

`agent/macos/Sources/AdaAgentUI/Placeholder.swift`：

```swift
public enum AdaAgentUIPlaceholder {}
```

`agent/macos/Sources/AdaAgentApp/AdaAgentApp.swift`（本任务先用最小可启动壳，Task 6 替换）：

```swift
import SwiftUI

@main
struct AdaAgentApp: App {
    var body: some Scene {
        MenuBarExtra("AdaAgent", systemImage: "antenna.radiowaves.left.and.right") {
            Text("AdaAgent")
                .padding()
        }
    }
}
```

`agent/macos/Sources/AdaAgentApp/Info.plist`：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>AdaAgent</string>
    <key>CFBundleExecutable</key>
    <string>$(EXECUTABLE_NAME)</string>
    <key>CFBundleIdentifier</key>
    <string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>AdaAgent</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
```

`agent/macos/Tests/AdaAgentUITests/` 在 Task 5 创建；本任务不建立测试 target。

`ada-vinci.xcworkspace/contents.xcworkspacedata`：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<Workspace version="1.0">
   <FileRef location="group:agent/macos/AdaAgent.xcodeproj"></FileRef>
</Workspace>
```

`scripts/build-macos-agent.sh`：

```bash
#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/agent/macos"
command -v xcodegen >/dev/null || { echo "需要 xcodegen（brew install xcodegen）" >&2; exit 1; }
xcodegen generate
xcodebuild -project AdaAgent.xcodeproj -scheme AdaAgentApp -configuration Release \
  -derivedDataPath "$ROOT/build/macos-agent" build
APP="$ROOT/build/macos-agent/Build/Products/Release/AdaAgent.app"
codesign --verify --deep --strict "$APP"
echo "built: $APP"
```

`chmod +x scripts/build-macos-agent.sh`；`.gitignore` 追加一行 `build/`。

- [ ] **Step 2: 生成工程并构建**

Run:

```bash
cd agent/macos && xcodegen generate
xcodebuild -project AdaAgent.xcodeproj -scheme AdaAgentApp -configuration Debug \
  -derivedDataPath ../../build/macos-agent build
```

Expected: BUILD SUCCEEDED。

- [ ] **Step 3: 提交**

```bash
git add agent/macos/project.yml agent/macos/Sources \
  agent/macos/AdaAgent.xcodeproj ada-vinci.xcworkspace \
  scripts/build-macos-agent.sh .gitignore
git commit -m "feat(macos): AdaAgent XcodeGen 工程骨架"
```

---

### Task 5: 配置加载与状态格式化（app 可测逻辑）

**Files:**
- Create: `agent/macos/Sources/AdaAgentUI/Config.swift`
- Create: `agent/macos/Sources/AdaAgentUI/StatusFormat.swift`
- Delete: `agent/macos/Sources/AdaAgentUI/Placeholder.swift`
- Create: `agent/macos/Tests/AdaAgentUITests/ConfigTests.swift`
- Create: `agent/macos/Tests/AdaAgentUITests/StatusFormatTests.swift`
- Modify: `agent/macos/project.yml`（新增 AdaAgentUITests target 与 scheme test action）

**Interfaces:**
- Produces: `AgentFileConfig`、`ConfigError.message`、`ConfigLoader.load(from:)`/`defaultURL`、`StatusFormat.relayText/attachedText/bytes`。

- [ ] **Step 1: 写失败测试 + 引入测试 target**

先在 `agent/macos/project.yml` 的 `targets` 下追加测试 target，并把 scheme 的 test action 指向它：

```yaml
  AdaAgentUITests:
    type: bundle.unit-test
    platform: macOS
    sources:
      - path: Tests/AdaAgentUITests
    dependencies:
      - target: AdaAgentUI
      - package: AdaCore
        product: AdaAgent
```

```yaml
schemes:
  AdaAgentApp:
    build:
      targets:
        AdaAgentApp: all
        AdaAgentUITests: [test]
    test:
      targets:
        - AdaAgentUITests
```

然后写测试文件。

`ConfigTests.swift`：

```swift
import XCTest
@testable import AdaAgentUI

final class ConfigTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ada-config-\(UUID().uuidString).json")
    }

    func testLoadValidConfig() throws {
        let url = tempURL()
        try Data(#"{"relayURL":"https://relay.example.com","token":"tok-123456","name":"mac-mini"}"#.utf8)
            .write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let cfg = try ConfigLoader.load(from: url)
        XCTAssertEqual(cfg.name, "mac-mini")
        XCTAssertEqual(cfg.relayURL, "https://relay.example.com")
    }

    func testMissingConfigReportsPath() {
        let url = tempURL()
        do {
            _ = try ConfigLoader.load(from: url)
            XCTFail("应抛 missing")
        } catch let e as ConfigError {
            XCTAssertTrue(e.message.contains(url.path))
            XCTAssertTrue(e.message.contains("不存在"))
        } catch {
            XCTFail("错误类型: \(error)")
        }
    }

    func testInvalidRelayURL() throws {
        let url = tempURL()
        try Data(#"{"relayURL":"ftp://x","token":"tok-123456","name":"m"}"#.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ConfigLoader.load(from: url)) { error in
            XCTAssertTrue((error as? ConfigError)?.message.contains("relayURL") == true)
        }
    }

    func testEmptyTokenRejectedWithoutEchoingIt() throws {
        let url = tempURL()
        try Data(#"{"relayURL":"https://x.test","token":"","name":"m"}"#.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ConfigLoader.load(from: url)) { error in
            guard let e = error as? ConfigError else { return XCTFail("类型") }
            XCTAssertTrue(e.message.contains("token"))
            XCTAssertFalse(e.message.contains("tok-123456"))
        }
    }
}
```

`StatusFormatTests.swift`：

```swift
import XCTest
@testable import AdaAgentUI
import AdaAgent

final class StatusFormatTests: XCTestCase {
    func testRelayTexts() {
        XCTAssertEqual(StatusFormat.relayText(.connecting), "连接中")
        XCTAssertEqual(StatusFormat.relayText(.connected), "已连接")
        XCTAssertEqual(StatusFormat.relayText(.reconnecting), "重连中")
        XCTAssertEqual(StatusFormat.relayText(.stopped), "已停止")
    }

    func testAttachedTexts() {
        XCTAssertEqual(StatusFormat.attachedText(0), "未接入")
        XCTAssertEqual(StatusFormat.attachedText(2), "已接入（2）")
    }

    func testBytesFormattingNonEmpty() {
        XCTAssertFalse(StatusFormat.bytes(0).isEmpty)
        XCTAssertFalse(StatusFormat.bytes(1_048_576).isEmpty)
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd agent/macos && xcodegen generate && xcodebuild -project AdaAgent.xcodeproj -scheme AdaAgentApp -destination 'platform=macOS' -derivedDataPath ../../build/macos-agent test`
Expected: 编译失败（ConfigLoader/StatusFormat 不存在）。

- [ ] **Step 3: 实现**

`Config.swift`：

```swift
import Foundation

public struct AgentFileConfig: Codable, Equatable, Sendable {
    public var relayURL: String
    public var token: String
    public var name: String
    public init(relayURL: String, token: String, name: String) {
        self.relayURL = relayURL
        self.token = token
        self.name = name
    }
}

public enum ConfigError: Error, Equatable {
    case missing(URL)
    case invalid(URL, String)

    public var message: String {
        switch self {
        case .missing(let url):
            return "配置文件不存在: \(url.path)"
        case .invalid(let url, let reason):
            return "配置无效（\(url.path)）: \(reason)"
        }
    }
}

public struct ConfigLoader {
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdaAgent", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    public static func load(from url: URL = defaultURL) throws -> AgentFileConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ConfigError.missing(url)
        }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw ConfigError.invalid(url, "无法读取文件") }
        let cfg: AgentFileConfig
        do { cfg = try JSONDecoder().decode(AgentFileConfig.self, from: data) }
        catch { throw ConfigError.invalid(url, "JSON 解析失败") }
        guard let parsed = URL(string: cfg.relayURL),
              parsed.host?.isEmpty == false,
              let scheme = parsed.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme) else {
            throw ConfigError.invalid(url, "relayURL 无效")
        }
        guard !cfg.token.isEmpty else { throw ConfigError.invalid(url, "token 必填") }
        guard !cfg.name.isEmpty else { throw ConfigError.invalid(url, "name 必填") }
        return cfg
    }
}
```

`StatusFormat.swift`：

```swift
import Foundation
import AdaAgent

public enum StatusFormat {
    public static func relayText(_ state: RelayState) -> String {
        switch state {
        case .connecting: "连接中"
        case .connected: "已连接"
        case .reconnecting: "重连中"
        case .stopped: "已停止"
        }
    }

    public static func attachedText(_ count: Int) -> String {
        count > 0 ? "已接入（\(count)）" : "未接入"
    }

    public static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd agent/macos && xcodegen generate && xcodebuild -project AdaAgent.xcodeproj -scheme AdaAgentApp -destination 'platform=macOS' -derivedDataPath ../../build/macos-agent test`
Expected: 全部测试通过。

- [ ] **Step 5: 提交**

```bash
git add agent/macos/Sources/AdaAgentUI agent/macos/Tests/AdaAgentUITests \
  agent/macos/project.yml agent/macos/AdaAgent.xcodeproj
git commit -m "feat(macos): 配置加载与状态格式化"
```

---

### Task 6: ViewModel + 菜单栏面板 + AppDelegate

**Files:**
- Create: `agent/macos/Sources/AdaAgentUI/AgentViewModel.swift`
- Create: `agent/macos/Sources/AdaAgentUI/StatusPanelView.swift`
- Create: `agent/macos/Sources/AdaAgentApp/AppDelegate.swift`
- Modify: `agent/macos/Sources/AdaAgentApp/AdaAgentApp.swift`

**Interfaces:**
- Consumes: `Agent`/`AgentStatus`/`LogQueue`、`ConfigLoader`、`StatusFormat`。
- Produces: `AgentViewModel`（`status`/`logs`/`configError`/`machineName`、`reload()`/`quit()`）、`StatusPanelView`、菜单栏入口。

- [ ] **Step 1: 实现 ViewModel**

`AgentViewModel.swift`：

```swift
import Foundation
import AppKit
import Combine
import AdaAgent

@MainActor
public final class AgentViewModel: ObservableObject {
    @Published public private(set) var status = AgentStatus(state: .stopped)
    @Published public private(set) var logs: [String] = []
    @Published public private(set) var configError: String?
    @Published public private(set) var machineName = ""

    private var agent: Agent?
    private var runTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private let configURL: URL

    public init(configURL: URL = ConfigLoader.defaultURL) {
        self.configURL = configURL
        startRefreshLoop()
        startAgent()
    }

    public func startAgent() {
        stopAgent()
        do {
            let cfg = try ConfigLoader.load(from: configURL)
            guard let url = URL(string: cfg.relayURL) else {
                throw ConfigError.invalid(configURL, "relayURL 无效")
            }
            configError = nil
            machineName = cfg.name
            let agent = Agent(config: AgentConfig(relayURL: url, token: cfg.token, name: cfg.name))
            self.agent = agent
            runTask = Task { [weak self] in
                do { try await agent.run() }
                catch { self?.configError = "连接失败: \(error)" }
            }
        } catch let error as ConfigError {
            configError = error.message
            machineName = ""
            status = AgentStatus(state: .stopped)
            logs = []
        } catch {
            configError = "配置错误: \(error.localizedDescription)"
        }
    }

    public func reload() {
        startAgent()
    }

    public func quit() {
        stopAgent()
        NSApplication.shared.terminate(nil)
    }

    private func stopAgent() {
        runTask?.cancel()
        runTask = nil
        if let agent { Task { await agent.stop() } }
        agent = nil
        status = AgentStatus(state: .stopped)
    }

    private func startRefreshLoop() {
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func refresh() async {
        guard let agent else { return }
        status = await agent.status()
        logs = agent.logs.snapshot()
    }
}
```

`StatusPanelView.swift`：

```swift
import SwiftUI
import AdaAgent

public struct StatusPanelView: View {
    @ObservedObject private var model: AgentViewModel

    public init(model: AgentViewModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ada Vinci Agent").font(.headline)
                Spacer()
                Text(model.machineName).font(.subheadline).foregroundStyle(.secondary)
            }

            if let error = model.configError {
                VStack(alignment: .leading, spacing: 6) {
                    Label("无法启动", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .textSelection(.enabled)
                    Text(ConfigLoader.defaultURL.path)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } else {
                statusRow("中转连接", StatusFormat.relayText(model.status.state), color: relayColor)
                statusRow("本地接入", StatusFormat.attachedText(model.status.attachedCount),
                          color: model.status.attachedCount > 0 ? .green : .secondary)
                statusRow("流量",
                          "↑ \(StatusFormat.bytes(model.status.bytesOut))  ↓ \(StatusFormat.bytes(model.status.bytesIn))",
                          color: .secondary)
            }

            Divider()
            Text("日志").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.logs.suffix(50).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            Divider()
            HStack {
                Button("重新加载配置") { model.reload() }
                Spacer()
                Button("退出") { model.quit() }
            }
        }
        .padding(14)
        .frame(width: 400, height: 480)
    }

    private func statusRow(_ title: String, _ value: String, color: Color) -> some View {
        HStack {
            Text(title).font(.callout)
            Spacer()
            Text(value).font(.callout.weight(.medium)).foregroundStyle(color)
        }
    }

    private var relayColor: Color {
        switch model.status.state {
        case .connected: .green
        case .connecting, .reconnecting: .orange
        case .stopped: .secondary
        }
    }
}
```

`AppDelegate.swift`：

```swift
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated],
            reason: "维持 relay 长连接与心跳（禁用 App Nap）")
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }
}
```

`AdaAgentApp.swift`（替换 Task 4 的壳）：

```swift
import SwiftUI
import AdaAgentUI

@main
struct AdaAgentApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AgentViewModel()

    var body: some Scene {
        MenuBarExtra {
            StatusPanelView(model: model)
        } label: {
            Image(systemName: "antenna.radiowaves.left.and.right")
        }
        .menuBarExtraStyle(.window)
    }
}
```

- [ ] **Step 2: 构建并跑测试**

Run:

```bash
cd agent/macos && xcodegen generate
xcodebuild -project AdaAgent.xcodeproj -scheme AdaAgentApp -configuration Debug \
  -derivedDataPath ../../build/macos-agent build
xcodebuild -project AdaAgent.xcodeproj -scheme AdaAgentApp -destination 'platform=macOS' \
  -derivedDataPath ../../build/macos-agent test
```

Expected: BUILD SUCCEEDED；测试通过。

- [ ] **Step 3: 启动冒烟（可选，需要图形会话）**

Run: `open ../../build/macos-agent/Build/Products/Debug/AdaAgent.app`
Expected: 菜单栏出现天线图标；无配置时面板显示「无法启动」与配置路径；点「退出」进程结束。

- [ ] **Step 4: 提交**

```bash
git add agent/macos/Sources agent/macos/AdaAgent.xcodeproj
git commit -m "feat(macos): 菜单栏面板、ViewModel 与 App Nap 禁用"
```

---

### Task 7: 手工验收探针 + README

**Files:**
- Create: `scripts/manual-probe/main.go`
- Modify: `README.md`

**Interfaces:**
- Produces: 与 P3 `dist/probe` 等价的已提交探针；环境变量 `ADA_CLIENT_TOKEN`。

- [ ] **Step 1: 实现探针**

`scripts/manual-probe/main.go`：

```go
package main

// manual-probe 是 P4/P5 手工验收用的 MCP 客户端：连接 relay /client，
// 打开 exec 通道，initialize 后调用一次工具并打印流式输出。
// 用法：ADA_CLIENT_TOKEN=... go run ./scripts/manual-probe -machine win-pc \
//        -tool exec -args '{"command":"uname","args":["-a"]}'

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

func main() {
	relay := flag.String("relay", "https://relay.zaowu.team", "relay base URL")
	token := flag.String("token", os.Getenv("ADA_CLIENT_TOKEN"), "client token（或环境变量 ADA_CLIENT_TOKEN）")
	machine := flag.String("machine", "", "目标机器名")
	tool := flag.String("tool", "exec", "MCP 工具名")
	argsJSON := flag.String("args", "", "tools/call arguments JSON")
	timeout := flag.Duration("timeout", 60*time.Second, "整体超时")
	flag.Parse()
	if *token == "" || *machine == "" || *argsJSON == "" {
		fmt.Fprintln(os.Stderr, "用法: ADA_CLIENT_TOKEN=... go run ./scripts/manual-probe -machine <name> -tool exec -args '<json>'")
		os.Exit(2)
	}

	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()

	base := strings.TrimPrefix(strings.TrimPrefix(strings.TrimRight(*relay, "/"), "https://"), "http://")
	scheme := "wss://"
	if strings.HasPrefix(*relay, "http://") {
		scheme = "ws://"
	}
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer "+*token)
	tr, err := transport.Dial(ctx, scheme+base+"/client", transport.DialOptions{Header: hdr})
	if err != nil {
		fatal("连接 relay 失败: " + err.Error())
	}
	sess := proto.NewSession(tr, proto.RoleInitiator, nil)
	defer sess.Close()

	reg, _ := json.Marshal(proto.NewRegisterEvent("client", ""))
	if err := sess.SendEvent(reg); err != nil {
		fatal("发送 register 失败: " + err.Error())
	}
	select {
	case b := <-sess.Events():
		var ev map[string]any
		_ = json.Unmarshal(b, &ev)
		if ev["type"] != "registered" {
			bb, _ := json.Marshal(ev)
			fatal("注册被拒: " + string(bb))
		}
	case <-sess.Done():
		fatal("注册失败: " + sess.Err().Error())
	case <-time.After(10 * time.Second):
		fatal("等待 registered 超时")
	}

	open, _ := json.Marshal(map[string]string{"type": "exec", "target": *machine})
	ch, err := sess.OpenChannel(open)
	if err != nil {
		fatal("打开通道失败: " + err.Error())
	}

	var args any
	if err := json.Unmarshal([]byte(*argsJSON), &args); err != nil {
		fatal("args 不是合法 JSON: " + err.Error())
	}

	br := bufio.NewReader(ch)
	enc := json.NewEncoder(ch)
	send := func(id int, method string, params any) {
		if err := enc.Encode(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params}); err != nil {
			fatal(fmt.Sprintf("发送 %s 失败: %v", method, err))
		}
	}
	readResp := func(id int) map[string]any {
		for {
			line, rerr := br.ReadBytes('\n')
			if len(line) > 0 {
				var m map[string]any
				if json.Unmarshal(line, &m) == nil {
					if m["id"] == nil {
						printNotification(m)
						continue
					}
					if got, ok := m["id"].(float64); ok && int(got) == id {
						return m
					}
				}
			}
			if rerr != nil {
				fatal("等待响应失败: " + rerr.Error())
			}
		}
	}

	send(1, "initialize", map[string]any{"protocolVersion": "2025-06-18"})
	if initResp := readResp(1); initResp["error"] != nil {
		b, _ := json.Marshal(initResp["error"])
		fatal("initialize 失败: " + string(b))
	}
	send(2, "tools/call", map[string]any{"name": *tool, "arguments": args})
	resp := readResp(2)
	if e := resp["error"]; e != nil {
		b, _ := json.Marshal(e)
		fmt.Fprintln(os.Stderr, string(b))
		os.Exit(1)
	}
	b, _ := json.MarshalIndent(resp["result"], "", "  ")
	fmt.Println(string(b))
	_ = ch.Close()
}

func printNotification(m map[string]any) {
	method, _ := m["method"].(string)
	params, _ := m["params"].(map[string]any)
	data, _ := params["data"].(string)
	raw, err := base64.StdEncoding.DecodeString(data)
	if err != nil {
		return
	}
	switch method {
	case "ada/stdout":
		os.Stdout.Write(raw)
	case "ada/stderr":
		os.Stderr.Write(raw)
	}
}

func fatal(msg string) {
	fmt.Fprintln(os.Stderr, msg)
	os.Exit(2)
}
```

`go vet ./...` 与 `go build ./scripts/manual-probe` 必须通过。

- [ ] **Step 2: README 追加**

在 README 的「开发」章节追加：

```markdown
### macOS Agent（AdaAgent.app）

配置：`~/Library/Application Support/AdaAgent/config.json`（600）：

```bash
mkdir -p "$HOME/Library/Application Support/AdaAgent"
# 创建 config.json 后收紧权限
chmod 600 "$HOME/Library/Application Support/AdaAgent/config.json"
```

```json
{"relayURL":"https://relay.zaowu.team","token":"<机器 token>","name":"win-pc"}
```

构建（需要 Xcode 27 + xcodegen）：

    ./scripts/build-macos-agent.sh
    open build/macos-agent/Build/Products/Release/AdaAgent.app

手工验收（另开终端，需 client token）：

    ADA_CLIENT_TOKEN=<client token> go run ./scripts/manual-probe -machine win-pc \
      -tool exec -args '{"command":"uname","args":["-a"]}'
```

- [ ] **Step 3: 提交**

```bash
git add scripts/manual-probe/main.go README.md
git commit -m "feat(scripts): 手工验收探针与 macOS agent 文档"
```

---

### Task 8: 全量验证与手工验收清单

**Files:**
- Modify: `README.md`（进度行）
- Modify: `docs/superpowers/specs/2026-10-16-ada-vinci-design.md`（仅标记 P4 完成）

- [ ] **Step 1: 跑全量门禁**

```bash
cd AdaCore && swift test
cd .. && gofmt -l . && go vet ./... && GOOS=windows GOARCH=amd64 go vet ./... \
  && GOOS=linux GOARCH=amd64 go vet ./... && go test -race -count=1 ./... \
  && go test -tags interop ./relay -run TestSwiftInterop -v
cd agent/macos && xcodegen generate \
  && xcodebuild -project AdaAgent.xcodeproj -scheme AdaAgentApp -destination 'platform=macOS' \
     -derivedDataPath ../../build/macos-agent test
cd ../.. && ./scripts/build-macos-agent.sh
```

Expected: Swift/Go/interop/xcodebuild 全绿；Release 构建与 ad-hoc 签名校验通过。

- [ ] **Step 2: 手工验收（由用户执行，需图形会话与 relay 凭据）**

1. 写配置：`~/Library/Application Support/AdaAgent/config.json`（用 `~/.config/ada-vinci/relay-credentials.txt` 里的 `win-pc` token、`name:"win-pc"`，600）。
2. 启动 `AdaAgent.app`：菜单栏出现天线图标；面板显示机器名、「中转连接：已连接」「本地接入：未接入」，流量计数器递增。
3. 运行 manual-probe exec：面板「本地接入（1）」；日志出现「客户端接入」；命令输出正确。
4. probe 结束后面板回到「未接入」；日志出现「客户端断开」。
5. 关 Wi-Fi/拔网线约 15s：状态变为「重连中」；恢复后自动回到「已连接」。
6. 面板「退出」：应用退出，`pgrep -fl AdaAgent` 无输出。
7. `codesign -dv build/macos-agent/Build/Products/Release/AdaAgent.app` 显示 ad-hoc 签名。
8. App Nap：活动监视器确认应用在后台时未被节流（CPU 占用维持心跳级别；`pmset -g assertions` 可见 userInitiated 活动）。

- [ ] **Step 3: 更新 README 进度行**

```markdown
- 进度：P0 ✓（协议 + Go 帧库）、P1 ✓（中继 ada-relay，已部署 relay.zaowu.team）、P2 代码完成（真机验收暂缓）、P3 ✓（AdaCore Swift + Go↔Swift 互操作）、P4 代码完成（AdaAgent.app，手工验收待执行）
```

设计文档 §9 的 P4 行追加 `✓（2026-10-18 完成）`，不改协议/架构内容。

- [ ] **Step 4: 提交**

```bash
git add README.md docs/superpowers/specs/2026-10-16-ada-vinci-design.md
git commit -m "docs: P4 AdaAgent.app 代码完成"
```

---

## Self-Review

**Spec coverage：**
- 设计 §4.2 macOS agent（MenuBarExtra、两状态、机器名、流量、日志、App Nap、ad-hoc、macOS 14）→ Task 4/6/8；§4.2 工具表补 process_list/process_kill/system_info → Task 3；§4.4 AdaCore 复用 → Tasks 1-3 扩展。
- 配置路径与字段为 P4 新增决策，已在 Global Constraints 与 README 中固定。
- 手工验收使用已部署 relay，不需要额外硬件。

**Placeholder scan：** 无 TBD/TODO；Task 4 的 `Placeholder.swift`/`PlaceholderTests.swift` 是建工程所需的临时占位，Task 5 明确删除并替换。

**Type consistency：** `TrafficStats.snapshot()`、`CountingTransport(inner:stats:)`、`AgentStatus.bytesIn/bytesOut`、`Agent.logs`、`LogQueue.append/snapshot`、`SystemCollector`/`ProcessEntry`/`SystemInfoEntry`、`ConfigLoader.defaultURL/load`、`StatusFormat.*`、`AgentViewModel` 在 Task 1-7 中保持一致。

**Known risks：**
- XcodeGen 版本差异可能导致 project.yml 字段名不同；Task 4 的构建步骤会立即暴露，按 xcodegen 报错调整。
- `xcodebuild test` 对无 host 的静态库测试 target 需要 `-destination 'platform=macOS'`；若报 TEST_HOST 缺失，给测试 target 增加 `TEST_HOST`/`BUNDLE_LOADER` 或改为依赖应用 target（Task 4 内解决）。
- 手工验收需要图形会话；无图形环境时只能完成构建与单元测试，UI 项标记为待用户验收。
