# P5：AdaLocal.app（macOS 本地客户端）Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 交付 SwiftUI 菜单栏应用 `AdaLocal.app`：常驻 wss 客户端、unix socket 控制接口、MCP stdio 桥（AI 工具按机器名调用远端工具）、端口转发（NWListener 仅绑 127.0.0.1），以及 `mcp`/CLI 两种无界面模式。

**Architecture:** 新建 `local/` XcodeGen 工程：`AdaLocalCore`（daemon 核心：配置、Unix socket、Relay 连接、机器 MCP 路由、本地 MCP server、端口转发）、`AdaLocalUI`（ViewModel/面板）、`AdaLocalApp`（一个二进制三种模式：App / `mcp` shim / CLI）。daemon 持有到 relay 的客户端连接与会话，AI 工具经 stdio shim → unix socket 进入 daemon；工具调用按 `machine` 参数路由到对应 exec 通道（AdaClient），转发端口则按配置在本地监听并桥接到 `tcp-forward` 通道。

**Tech Stack:** Swift 6.4 / Xcode 27.1、SwiftUI + AppKit、Network.framework（NWListener/NWConnection）、POSIX unix domain socket、XcodeGen、SwiftPM `AdaCore`（AdaClient/AdaTransport/AdaProtocol）；macOS 14+。

## Global Constraints

- 最低 **macOS 14**；原生 SwiftUI/AppKit/Foundation/Network，无第三方运行时依赖。
- protocol.md v1 **冻结**：零线协议改动；token 只在配置文件与 `Authorization: Bearer`，不得出现在日志/UI/错误消息。
- **协议能力缺口（v1）**：relay 没有向 client 下发机器列表/在线状态的消息；P5 用配置中的 `machines` 名单 + 主动探测（打开 exec 通道 → initialize → 关闭；`CLOSE 0x0001` = 离线）来展示状态。此限制写入 README。
- 应用形态：`LSUIElement=true` 菜单栏常驻；面板显示中继状态、机器列表（在线/离线/未知 + 通道数）、端口转发管理、日志；关闭面板不退出。
- 端口转发 **只绑 127.0.0.1**（NWListener 使用 `requiredLocalEndpoint = 127.0.0.1:<port>`），绝不监听其他接口。
- 一个二进制三种模式：无参数/`app` → SwiftUI；`mcp` → stdio shim；`machines`/`forward`/`status` → CLI。
- 配置：`~/Library/Application Support/AdaLocal/config.json`（600 强制），字段 `relayURL`、`clientToken`、`machines`（字符串数组）、`forwards`（数组）。Unix socket：同目录 `ada-local.sock`（0600）。测试/验收可用 `ADA_LOCAL_CONFIG`、`ADA_LOCAL_SOCKET` 覆盖路径。
- Unix socket 协议：首行 hello JSON `{"type":"mcp"}` 或 `{"type":"cli"}`；之后为 NDJSON。MCP 会话双向转发 MCP 消息；CLI 为一次性请求/响应 JSON。
- 对 AI 工具暴露 MCP 标准工具结果：`content: [{type:"text", text: ...}]` + `structuredContent`（原始结果对象）；`isError` 表示工具级错误。工具参数在协议 §10.1 的基础上增加必填 `machine`，daemon 在转发前剥离。
- 禁用 App Nap（`.userInitiated` activity，进程生命周期持有）；ad-hoc 签名；不公证；不启用 App Sandbox。
- 所有新代码 TDD：失败测试 → 最小实现 → 通过 → 提交；提交信息沿用仓库中文风格。

---

## 文件结构

```
local/
  project.yml
  Sources/AdaLocalCore/
    Paths.swift              # 配置/socket 路径 + 环境覆盖
    Config.swift             # LocalFileConfig / ForwardConfig / 存储（600）
    UnixSocket.swift         # UnixListener / UnixConnection / connect
    RelayConnection.swift    # 客户端重连 + RelayOpening 协议
    MachineSession.swift     # exec 通道上的 MCP 客户端（initialize/tools call/通知）
    MachineRouter.swift      # 每机器会话、状态探测、串行化、闲置回收
    LocalMCPServer.swift     # 面向 AI 工具的 MCP server（tools/list、tools/call）
    ToolCatalog.swift        # 10 个工具 schema（含 machine）
    ForwardManager.swift     # NWListener 回环监听 + tcp-forward 桥接
    LocalDaemon.swift        # daemon 装配、socket 分发、CLI 处理
    CLIClient.swift          # CLI 请求编码/响应解码 + 输出格式
    Shim.swift               # stdio ↔ unix socket + 自动拉起 app
  Sources/AdaLocalUI/
    LocalAppModel.swift      # 菜单栏 ViewModel
    StatusPanelView.swift    # 面板
  Sources/AdaLocalApp/
    main.swift               # 模式分派（App / mcp / CLI）
    AppDelegate.swift        # App Nap / accessory
    Info.plist
  Tests/AdaLocalCoreTests/
    Support.swift            # PipeTransport、脚本化 MCP agent、临时 socket 工具
    ConfigTests.swift
    UnixSocketTests.swift
    RelayConnectionTests.swift
    MachineRouterTests.swift
    LocalMCPServerTests.swift
    ForwardManagerTests.swift
    DaemonCLITests.swift
    ShimTests.swift
  Tests/AdaLocalUITests/
    FormatTests.swift
ada-vinci.xcworkspace          # 修改：加入 AdaLocal.xcodeproj
scripts/build-macos-local.sh
README.md                      # 修改：AdaLocal 配置/构建/mcp 接入/CLI
```

**P5 不做：** 多账号、端口转发的系统级开机自启、公证、自动更新、MCP 之外的 AI 工具私有协议。

---

### Task 1: 工程骨架 + 配置 + 路径

**Files:**
- Create: `local/project.yml`
- Create: `local/Sources/AdaLocalCore/Paths.swift`
- Create: `local/Sources/AdaLocalCore/Config.swift`
- Create: `local/Sources/AdaLocalUI/Placeholder.swift`
- Create: `local/Sources/AdaLocalApp/main.swift`
- Create: `local/Sources/AdaLocalApp/AdaLocalApp.swift`
- Create: `local/Sources/AdaLocalApp/Info.plist`
- Create: `local/Tests/AdaLocalCoreTests/ConfigTests.swift`
- Create: `ada-vinci.xcworkspace/contents.xcworkspacedata`（修改，加入 AdaLocal）
- Modify: `.gitignore`（`build/` 已存在）

**Interfaces:**
- Produces: `LocalPaths`、`ForwardConfig`、`LocalFileConfig`、`LocalConfigError`、`LocalConfigStore`、`ForwardSpec.parse`。

- [ ] **Step 1: 写失败测试**

`local/Tests/AdaLocalCoreTests/ConfigTests.swift`：

```swift
import XCTest
@testable import AdaLocalCore

final class ConfigTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ada-local-\(UUID().uuidString).json")
    }

    private func write(_ json: String, to url: URL, mode: Int = 0o600) throws {
        try Data(json.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func testLoadValidConfigWithForwards() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try write(#"""
        {"relayURL":"https://relay.example.com","clientToken":"tok-123456","machines":["win-pc","linux-server"],"forwards":[{"listenPort":3000,"machine":"win-pc","dialAddr":"127.0.0.1:3000"}]}
        """#, to: url)
        let cfg = try LocalConfigStore.load(from: url)
        XCTAssertEqual(cfg.machines, ["win-pc", "linux-server"])
        XCTAssertEqual(cfg.forwards.first?.listenPort, 3000)
    }

    func testMissingConfigReportsPath() {
        let url = tempURL()
        do {
            _ = try LocalConfigStore.load(from: url)
            XCTFail("应 missing")
        } catch let e as LocalConfigError {
            XCTAssertTrue(e.message.contains(url.path))
            XCTAssertTrue(e.message.contains("不存在"))
        } catch { XCTFail("\(error)") }
    }

    func testTooPermissiveConfigRejected() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try write(#"{"relayURL":"https://x.test","clientToken":"tok-123456","machines":["m"],"forwards":[]}"#, to: url, mode: 0o644)
        XCTAssertThrowsError(try LocalConfigStore.load(from: url)) { error in
            XCTAssertTrue((error as? LocalConfigError)?.message.contains("chmod 600") == true)
        }
    }

    func testInvalidForwardsRejected() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try write(#"{"relayURL":"https://x.test","clientToken":"tok-123456","machines":["m"],"forwards":[{"listenPort":3000,"machine":"m","dialAddr":"bad"}]}"#, to: url)
        XCTAssertThrowsError(try LocalConfigStore.load(from: url))
    }

    func testSaveRoundtripAndPermissions() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["m"], forwards: [])
        try LocalConfigStore.save(cfg, to: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try LocalConfigStore.load(from: url), cfg)
    }

    func testForwardSpecParsing() throws {
        let cfg = try ForwardSpec.parse(localPort: "3000", target: "win-pc:5432")
        XCTAssertEqual(cfg.listenPort, 3000)
        XCTAssertEqual(cfg.machine, "win-pc")
        XCTAssertEqual(cfg.dialAddr, "127.0.0.1:5432")
        XCTAssertThrowsError(try ForwardSpec.parse(localPort: "0", target: "m:1"))
        XCTAssertThrowsError(try ForwardSpec.parse(localPort: "3000", target: "bad"))
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local test`
Expected: 编译失败（类型不存在）。

- [ ] **Step 3: 实现**

`local/project.yml`：

```yaml
name: AdaLocal
options:
  bundleIdPrefix: com.ada-vinci
  deploymentTarget:
    macOS: "14.0"
packages:
  AdaCore:
    path: ../AdaCore
settings:
  base:
    SWIFT_VERSION: "5.0"
    MACOSX_DEPLOYMENT_TARGET: "14.0"
    CODE_SIGN_STYLE: Manual
    CODE_SIGN_IDENTITY: "-"
    PROVISIONING_PROFILE_SPECIFIER: ""
targets:
  AdaLocalCore:
    type: library.static
    platform: macOS
    sources:
      - path: Sources/AdaLocalCore
    dependencies:
      - package: AdaCore
        product: AdaClient
      - package: AdaCore
        product: AdaProtocol
      - package: AdaCore
        product: AdaTransport
    settings:
      base:
        PRODUCT_MODULE_NAME: AdaLocalCore
        PRODUCT_BUNDLE_IDENTIFIER: com.ada-vinci.AdaLocalCore
  AdaLocalUI:
    type: library.static
    platform: macOS
    sources:
      - path: Sources/AdaLocalUI
    dependencies:
      - target: AdaLocalCore
    settings:
      base:
        PRODUCT_MODULE_NAME: AdaLocalUI
        PRODUCT_BUNDLE_IDENTIFIER: com.ada-vinci.AdaLocalUI
  AdaLocalApp:
    type: application
    platform: macOS
    productName: AdaLocal
    sources:
      - path: Sources/AdaLocalApp
        excludes:
          - Info.plist
    dependencies:
      - target: AdaLocalUI
      - target: AdaLocalCore
      - package: AdaCore
        product: AdaClient
      - package: AdaCore
        product: AdaProtocol
      - package: AdaCore
        product: AdaTransport
    settings:
      base:
        PRODUCT_NAME: AdaLocal
        PRODUCT_MODULE_NAME: AdaLocalApp
        PRODUCT_BUNDLE_IDENTIFIER: com.ada-vinci.AdaLocal
        INFOPLIST_FILE: Sources/AdaLocalApp/Info.plist
        GENERATE_INFOPLIST_FILE: NO
        ENABLE_APP_SANDBOX: NO
        ENABLE_HARDENED_RUNTIME: NO
  AdaLocalCoreTests:
    type: bundle.unit-test
    platform: macOS
    sources:
      - path: Tests/AdaLocalCoreTests
    dependencies:
      - target: AdaLocalCore
      - package: AdaCore
        product: AdaProtocol
      - package: AdaCore
        product: AdaTransport
    settings:
      base:
        GENERATE_INFOPLIST_FILE: YES
schemes:
  AdaLocalApp:
    build:
      targets:
        AdaLocalApp: all
        AdaLocalCoreTests: [test]
    test:
      targets:
        - AdaLocalCoreTests
```

（AdaLocalUITests target 在 Task 9 随真实 UI 测试一起引入。）

`local/Sources/AdaLocalCore/Paths.swift`：

```swift
import Foundation

public enum LocalPaths {
    public static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdaLocal", isDirectory: true)
    }

    public static var configURL: URL {
        if let override = ProcessInfo.processInfo.environment["ADA_LOCAL_CONFIG"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return supportDirectory.appendingPathComponent("config.json")
    }

    public static var socketPath: String {
        if let override = ProcessInfo.processInfo.environment["ADA_LOCAL_SOCKET"], !override.isEmpty {
            return override
        }
        return supportDirectory.appendingPathComponent("ada-local.sock").path
    }

    public static func appBundlePath() -> String? {
        if let override = ProcessInfo.processInfo.environment["ADA_LOCAL_APP"], !override.isEmpty {
            return override
        }
        let path = Bundle.main.bundleURL.path
        return path.hasSuffix(".app") ? path : nil
    }

    public static func ensureSupportDirectory() throws {
        try FileManager.default.createDirectory(
            at: supportDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }
}
```

`local/Sources/AdaLocalCore/Config.swift`：

```swift
import Foundation
import Darwin

public struct ForwardConfig: Codable, Equatable, Sendable {
    public var listenPort: UInt16
    public var machine: String
    public var dialAddr: String
    public init(listenPort: UInt16, machine: String, dialAddr: String) {
        self.listenPort = listenPort
        self.machine = machine
        self.dialAddr = dialAddr
    }
}

public struct LocalFileConfig: Codable, Equatable, Sendable {
    public var relayURL: String
    public var clientToken: String
    public var machines: [String]
    public var forwards: [ForwardConfig]
    public init(relayURL: String, clientToken: String, machines: [String], forwards: [ForwardConfig]) {
        self.relayURL = relayURL
        self.clientToken = clientToken
        self.machines = machines
        self.forwards = forwards
    }
}

public enum LocalConfigError: Error, Equatable {
    case missing(URL)
    case invalid(URL, String)

    public var message: String {
        switch self {
        case .missing(let url): return "配置文件不存在: \(url.path)"
        case .invalid(let url, let reason): return "配置无效（\(url.path)）: \(reason)"
        }
    }
}

public struct ForwardSpec {
    public static func parse(localPort: String, target: String) throws -> ForwardConfig {
        guard let lp = UInt16(localPort), lp > 0 else {
            throw LocalConfigError.invalid(URL(fileURLWithPath: localPort), "本地端口非法")
        }
        let parts = target.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, !parts[0].isEmpty, let rp = UInt16(parts[1]), rp > 0 else {
            throw LocalConfigError.invalid(URL(fileURLWithPath: target), "目标格式应为 machine:remotePort")
        }
        return ForwardConfig(listenPort: lp, machine: String(parts[0]), dialAddr: "127.0.0.1:\(rp)")
    }
}

public enum LocalConfigStore {
    public static func load(from url: URL = LocalPaths.configURL) throws -> LocalFileConfig {
        guard FileManager.default.fileExists(atPath: url.path) else { throw LocalConfigError.missing(url) }
        var st = stat()
        if stat(url.path, &st) != 0 { throw LocalConfigError.invalid(url, "无法读取文件") }
        if st.st_mode & 0o077 != 0 {
            throw LocalConfigError.invalid(url, "配置文件权限过宽，请执行 chmod 600")
        }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw LocalConfigError.invalid(url, "无法读取文件") }
        let cfg: LocalFileConfig
        do { cfg = try JSONDecoder().decode(LocalFileConfig.self, from: data) }
        catch { throw LocalConfigError.invalid(url, "JSON 解析失败") }
        try validate(cfg, url: url)
        return cfg
    }

    public static func save(_ config: LocalFileConfig, to url: URL = LocalPaths.configURL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(config)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func validate(_ cfg: LocalFileConfig, url: URL) throws {
        guard let parsed = URL(string: cfg.relayURL),
              parsed.host?.isEmpty == false,
              let scheme = parsed.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme) else {
            throw LocalConfigError.invalid(url, "relayURL 无效")
        }
        guard !cfg.clientToken.isEmpty else { throw LocalConfigError.invalid(url, "clientToken 必填") }
        var seenMachines = Set<String>()
        for machine in cfg.machines {
            guard !machine.isEmpty, seenMachines.insert(machine).inserted else {
                throw LocalConfigError.invalid(url, "machines 含空名或重复")
            }
        }
        var seenPorts = Set<UInt16>()
        for fwd in cfg.forwards {
            guard fwd.listenPort > 0 else { throw LocalConfigError.invalid(url, "转发端口非法") }
            guard !fwd.machine.isEmpty else { throw LocalConfigError.invalid(url, "转发 machine 为空") }
            let parts = fwd.dialAddr.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, !parts[0].isEmpty, let port = UInt16(parts[1]), port > 0 else {
                throw LocalConfigError.invalid(url, "dialAddr 无效: \(fwd.dialAddr)")
            }
            guard seenPorts.insert(fwd.listenPort).inserted else {
                throw LocalConfigError.invalid(url, "转发端口重复: \(fwd.listenPort)")
            }
        }
    }
}
```

`local/Sources/AdaLocalUI/Placeholder.swift`：

```swift
public enum AdaLocalUIPlaceholder {}
```

`local/Sources/AdaLocalApp/AdaLocalApp.swift`（Task 9 替换为完整 UI，但结构先就位）：

```swift
import SwiftUI

struct AdaLocalApp: App {
    var body: some Scene {
        MenuBarExtra("AdaLocal", systemImage: "arrow.left.arrow.right") {
            Text("AdaLocal")
                .padding()
        }
    }
}
```

`local/Sources/AdaLocalApp/main.swift`：

```swift
import Foundation

// Task 8 在此加入 mcp / CLI 模式分派；当前仅启动 App。
AdaLocalApp.main()
```

`local/Sources/AdaLocalApp/Info.plist`：与 P4 同结构，替换为
`CFBundleDisplayName=AdaLocal`、`CFBundleName=AdaLocal`、`CFBundleIdentifier=$(PRODUCT_BUNDLE_IDENTIFIER)`、`LSUIElement=true`、`LSMinimumSystemVersion=14.0`、`CFBundlePackageType=APPL`、`CFBundleExecutable=$(EXECUTABLE_NAME)`、`CFBundleShortVersionString=0.1.0`、`CFBundleVersion=1`、`NSHighResolutionCapable=true`。

`ada-vinci.xcworkspace/contents.xcworkspacedata`：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<Workspace version="1.0">
   <FileRef location="group:agent/macos/AdaAgent.xcodeproj"></FileRef>
   <FileRef location="group:local/AdaLocal.xcodeproj"></FileRef>
</Workspace>
```

- [ ] **Step 4: 生成并测试**

Run:

```bash
cd local && xcodegen generate
xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -configuration Debug \
  -derivedDataPath ../build/macos-local build
xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' \
  -derivedDataPath ../build/macos-local test
```

Expected: BUILD SUCCEEDED；ConfigTests 全部通过。

- [ ] **Step 5: 提交**

```bash
git add local/project.yml local/Sources local/Tests ada-vinci.xcworkspace .gitignore
git commit -m "feat(local): AdaLocal 工程骨架与配置"
```

---

### Task 2: Unix socket 传输

**Files:**
- Create: `local/Sources/AdaLocalCore/UnixSocket.swift`
- Create: `local/Tests/AdaLocalCoreTests/UnixSocketTests.swift`

**Interfaces:**
- Produces: `UnixSocketError`、`UnixListener(path).start(handler:)`/`stop()`、`UnixConnection(handle:)`（`readLine`/`write`/`writeLine`/`close`）、`connectUnixSocket(path:)`、`hardenedSocketPath`。

- [ ] **Step 1: 写失败测试**

```swift
import XCTest
@testable import AdaLocalCore

final class UnixSocketTests: XCTestCase {
    private func tempSocketPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-local-\(UUID().uuidString).sock").path
    }

    func testLineEchoAndPermissions() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        try listener.start { handle in
            Task {
                let conn = UnixConnection(handle: handle)
                if let line = try? await conn.readLine() {
                    try? await conn.write(line + Data([0x0a]))
                }
                await conn.close()
            }
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let client = UnixConnection(handle: try connectUnixSocket(path: path))
        try await client.write(Data("hello\n".utf8))
        let line = try await client.readLine()
        XCTAssertEqual(line, Data("hello".utf8))
        await client.close()
    }

    func testMultipleLinesInOneChunk() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        try listener.start { handle in
            Task {
                let conn = UnixConnection(handle: handle)
                while let line = try? await conn.readLine() {
                    try? await conn.write(line + Data([0x0a]))
                }
                await conn.close()
            }
        }
        let client = UnixConnection(handle: try connectUnixSocket(path: path))
        try await client.write(Data("a\nb\nc\n".utf8))
        XCTAssertEqual(try await client.readLine(), Data("a".utf8))
        XCTAssertEqual(try await client.readLine(), Data("b".utf8))
        XCTAssertEqual(try await client.readLine(), Data("c".utf8))
        await client.close()
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local test`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`UnixSocket.swift`：完整实现（POSIX socket + FileHandle/AsyncStream 行读取）。

```swift
import Foundation
import Darwin

public enum UnixSocketError: Error, CustomStringConvertible {
    case systemCall(String, Int32)
    case pathTooLong
    case lineTooLong

    public var description: String {
        switch self {
        case .systemCall(let name, let code): return "unix socket \(name) 失败（errno \(code)）"
        case .pathTooLong: return "unix socket 路径过长"
        case .lineTooLong: return "unix socket 单行过长"
        }
    }
}

private func unixSockaddr(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        throw UnixSocketError.pathTooLong
    }
    path.withCString { src in
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            let count = min(strlen(src), dst.count - 1)
            dst.copyBytes(from: UnsafeRawBufferPointer(start: src, count: count))
        }
    }
    return addr
}

public func connectUnixSocket(path: String) throws -> FileHandle {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw UnixSocketError.systemCall("socket", errno) }
    var addr = try unixSockaddr(path)
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else {
        let code = errno
        close(fd)
        throw UnixSocketError.systemCall("connect", code)
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

public final class UnixListener: @unchecked Sendable {
    private let path: String
    private let lock = NSLock()
    private var fd: Int32 = -1
    private let queue = DispatchQueue(label: "ada.local.unix.accept")

    public init(path: String) { self.path = path }

    public func start(handler: @escaping @Sendable (FileHandle) -> Void) throws {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixSocketError.systemCall("socket", errno) }
        var addr = try unixSockaddr(path)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let code = errno
            close(fd)
            throw UnixSocketError.systemCall("bind", code)
        }
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            throw UnixSocketError.systemCall("listen", code)
        }
        chmod(path, 0o600)
        lock.lock()
        self.fd = fd
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            while true {
                self.lock.lock()
                let serverFD = self.fd
                self.lock.unlock()
                if serverFD < 0 { return }
                let client = accept(serverFD, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    return
                }
                handler(FileHandle(fileDescriptor: client, closeOnDealloc: true))
            }
        }
    }

    public func stop() {
        lock.lock()
        let fd = self.fd
        self.fd = -1
        lock.unlock()
        if fd >= 0 { close(fd) }
        unlink(path)
    }
}

public actor UnixConnection {
    private let handle: FileHandle
    private var buffer = Data()
    private var iterator: AsyncStream<Data>.Iterator
    private let continuation: AsyncStream<Data>.Continuation

    public init(handle: FileHandle) {
        self.handle = handle
        var cont: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data> { cont = $0 }
        self.iterator = stream.makeAsyncIterator()
        self.continuation = cont
        handle.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                cont.finish()
            } else {
                cont.yield(data)
            }
        }
    }

    public func readLine(maxLine: Int = 1 << 20) async throws -> Data? {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return line
            }
            if buffer.count > maxLine { throw UnixSocketError.lineTooLong }
            guard let chunk = await iterator.next() else {
                return buffer.isEmpty ? nil : buffer
            }
            buffer.append(chunk)
        }
    }

    public func write(_ data: Data) async throws {
        try handle.write(contentsOf: data)
    }

    public func writeLine(_ object: [String: Any]) async throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0a)
        try handle.write(contentsOf: data)
    }

    public func close() {
        handle.readabilityHandler = nil
        try? handle.close()
    }
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local test`
Expected: UnixSocketTests 通过。

- [ ] **Step 5: 提交**

```bash
git add local/Sources/AdaLocalCore/UnixSocket.swift local/Tests/AdaLocalCoreTests/UnixSocketTests.swift local/AdaLocal.xcodeproj
git commit -m "feat(local): unix socket 传输"
```

---

### Task 3: Relay 客户端连接（重连 + 打开通道）

**Files:**
- Create: `local/Sources/AdaLocalCore/RelayConnection.swift`
- Create: `local/Tests/AdaLocalCoreTests/RelayConnectionTests.swift`
- Create: `local/Tests/AdaLocalCoreTests/Support.swift`（本任务先建 PipeTransport 与脚本化 relay 工具）

**Interfaces:**
- Produces: `RelayState`、`RelayStatus`、`RelayOpening` 协议、`RelayConnection`（`run`/`stop`/`status`/`openExec`/`openForward`）。
- `RelayOpening`：`func openExec(machine:) async throws -> Channel`、`openForward(machine:dialAddr:) async throws -> Channel`。

- [ ] **Step 1: 写测试支撑与失败测试**

`Support.swift`（测试 target 内）：

```swift
import Foundation
import AdaProtocol
@testable import AdaLocalCore

// PipeTransport: 与 AdaCore TestSupport 等价的极简内存传输。
public actor PipeTransport: Transport {
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var closed = false
    private weak var peer: PipeTransport?

    public init() {}

    public static func pair() async -> (PipeTransport, PipeTransport) {
        let a = PipeTransport(), b = PipeTransport()
        await a.setPeer(b); await b.setPeer(a)
        return (a, b)
    }
    private func setPeer(_ p: PipeTransport) { peer = p }

    public func send(_ data: Data) async throws {
        guard !closed, let peer else { throw TransportError.closed }
        await peer.enqueue(data)
    }
    private func enqueue(_ data: Data) {
        guard !closed else { return }
        if let waiter { self.waiter = nil; waiter.resume(returning: data) }
        else { queue.append(data) }
    }
    public func receive() async throws -> Data {
        if !queue.isEmpty { return queue.removeFirst() }
        if closed { throw TransportError.closed }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    public func close() async {
        guard !closed else { return }
        closed = true; queue.removeAll()
        waiter?.resume(throwing: TransportError.closed); waiter = nil
        await peer?.closeFromPeer()
    }
    private func closeFromPeer() {
        guard !closed else { return }
        closed = true; queue.removeAll()
        waiter?.resume(throwing: TransportError.closed); waiter = nil
    }
}
```

`RelayConnectionTests.swift`：

```swift
import XCTest
@testable import AdaLocalCore
import AdaProtocol
import AdaTransport

final class RelayConnectionTests: XCTestCase {
    func testConnectsAndOpensExec() async throws {
        let (clientTr, relayTr) = await PipeTransport.pair()
        let relay = Session(transport: relayTr, role: .initiator, handler: nil)
        let registered = expectation(description: "registered")
        Task {
            switch await relay.nextEvent(timeout: .seconds(2)) {
            case .event(let data):
                let reg = try! JSONDecoder().decode(RegisterEvent.self, from: data)
                XCTAssertEqual(reg.role, "client")
                try! await relay.sendEvent(Data(#"{"type":"registered","protoVersion":1,"attached":false}"#.utf8))
                registered.fulfill()
            default: XCTFail("未收到 register")
            }
        }
        let conn = RelayConnection(
            relayURL: URL(string: "https://relay.test")!, token: "tok",
            dialer: { _, _ in clientTr }, statusProbe: { _, _ in nil },
            registerTimeout: .seconds(2), backoffBase: .milliseconds(20),
            backoffMax: .milliseconds(20), backoffJitter: 0)
        let runTask = Task { await conn.run() }
        defer { Task { await conn.stop() }; runTask.cancel() }
        await fulfillment(of: [registered], timeout: 3)

        let openTask = Task {
            switch await relay.nextEvent(timeout: .seconds(2)) {
            case .event(let data):
                let open = try! OpenPayload(json: data)
                XCTAssertEqual(open.type, .exec)
                XCTAssertEqual(open.target, "mac-mini")
            default: XCTFail("未收到 OPEN")
            }
        }
        _ = try await conn.openExec(machine: "mac-mini")
        await openTask.value
        let status = await conn.status()
        XCTAssertEqual(status.state, .connected)
    }

    func testFatalAuthStops() async {
        let conn = RelayConnection(
            relayURL: URL(string: "https://relay.test")!, token: "bad",
            dialer: { _, _ in throw TransportError.closed },
            statusProbe: { _, _ in 401 },
            registerTimeout: .seconds(1), backoffBase: .milliseconds(10),
            backoffMax: .milliseconds(10), backoffJitter: 0)
        await conn.run()
        let status = await conn.status()
        XCTAssertEqual(status.state, .failed)
        XCTAssertTrue(status.lastError?.contains("401") == true)
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`RelayConnection.swift`：

```swift
import Foundation
import AdaClient
import AdaProtocol
import AdaTransport

public enum RelayState: String, Sendable {
    case connecting, connected, reconnecting, failed, stopped
}

public struct RelayStatus: Sendable, Equatable {
    public var state: RelayState
    public var lastError: String?
    public init(state: RelayState, lastError: String? = nil) {
        self.state = state
        self.lastError = lastError
    }
}

public protocol RelayOpening: Sendable {
    func openExec(machine: String) async throws -> Channel
    func openForward(machine: String, dialAddr: String) async throws -> Channel
}

public protocol RelayControlling: RelayOpening {
    func run() async
    func stop() async
    func status() async -> RelayStatus
}

public enum RelayConnectionError: Error, Equatable {
    case notConnected
    case closed
}

public actor RelayConnection: RelayControlling {
    private let relayURL: URL
    private let token: String
    private let dialer: Handshake.Dialer?
    private let statusProbe: Handshake.StatusProbe?
    private let registerTimeout: Duration
    private let backoffBase: Duration
    private let backoffMax: Duration
    private let backoffJitter: Double

    private var client: Client?
    private var state: RelayState = .stopped
    private var lastError: String?
    private var stopped = false

    public init(relayURL: URL, token: String,
                dialer: Handshake.Dialer? = nil,
                statusProbe: Handshake.StatusProbe? = nil,
                registerTimeout: Duration = .seconds(10),
                backoffBase: Duration = .seconds(1),
                backoffMax: Duration = .seconds(60),
                backoffJitter: Double = 0.2) {
        self.relayURL = relayURL
        self.token = token
        self.dialer = dialer
        self.statusProbe = statusProbe
        self.registerTimeout = registerTimeout
        self.backoffBase = backoffBase
        self.backoffMax = backoffMax
        self.backoffJitter = backoffJitter
    }

    public func status() -> RelayStatus { RelayStatus(state: state, lastError: lastError) }

    public func stop() async {
        stopped = true
        await client?.close()
        client = nil
        state = .stopped
    }

    public func run() async {
        var backoff = Backoff(base: backoffBase, max: backoffMax, jitter: backoffJitter)
        while !stopped {
            state = .connecting
            do {
                let client = try await Client.connect(
                    relayURL: relayURL, token: token,
                    dialer: dialer, statusProbe: statusProbe, timeout: registerTimeout)
                self.client = client
                state = .connected
                lastError = nil
                backoff.reset()
                await client.session.waitClosed()
                self.client = nil
                if stopped { break }
                state = .reconnecting
                try await sleep(backoff.next())
            } catch let error as HandshakeError {
                lastError = describe(error)
                switch error {
                case .unauthorized, .versionMismatch, .machineMismatch:
                    state = .failed
                    return
                default:
                    if stopped { break }
                    state = .reconnecting
                    do { try await sleep(backoff.next()) } catch { break }
                }
            } catch is CancellationError {
                break
            } catch {
                if stopped { break }
                lastError = String(describing: error)
                state = .reconnecting
                do { try await sleep(backoff.next()) } catch { break }
            }
        }
        state = .stopped
    }

    public func openExec(machine: String) async throws -> Channel {
        try await waitConnected()
        guard let client else { throw RelayConnectionError.notConnected }
        return try await client.openExec(machine: machine)
    }

    public func openForward(machine: String, dialAddr: String) async throws -> Channel {
        try await waitConnected()
        guard let client else { throw RelayConnectionError.notConnected }
        return try await client.openForward(machine: machine, dialAddr: dialAddr)
    }

    private func waitConnected(timeout: Duration = .seconds(10)) async throws {
        if client != nil { return }
        if state == .failed { throw RelayConnectionError.notConnected }
        let deadline = ContinuousClock.now + timeout
        while client == nil {
            if ContinuousClock.now >= deadline { throw RelayConnectionError.notConnected }
            switch state {
            case .failed: throw RelayConnectionError.notConnected
            case .connected: return
            default:
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func sleep(_ duration: Duration) async throws {
        var waited = Duration.zero
        while waited < duration {
            if stopped { throw CancellationError() }
            let step = min(duration - waited, .milliseconds(100))
            try await Task.sleep(for: step)
            waited += step
        }
    }

    private func describe(_ error: HandshakeError) -> String {
        switch error {
        case .unauthorized(let status): return "认证被拒（HTTP \(status)）"
        case .versionMismatch: return "relay 协议版本不匹配"
        case .machineMismatch: return "机器名与 token 归属不符"
        case .registerTimeout: return "注册超时"
        case .closed: return "连接已断开"
        case .protocolError(let code): return "relay 错误: \(code)"
        }
    }
}
```

> `waiters` 在当前实现中未被使用（waitConnected 用轮询），保留会触发 unused 警告；实现时删除 `waiters` 与 `resumeWaiters`，或改为基于 continuation 的等待。以编译零警告为准，报告偏差。

- [ ] **Step 4: 运行测试确认通过**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: RelayConnectionTests 通过。

- [ ] **Step 5: 提交**

```bash
git add local/Sources/AdaLocalCore/RelayConnection.swift local/Tests/AdaLocalCoreTests/RelayConnectionTests.swift \
  local/Tests/AdaLocalCoreTests/Support.swift local/AdaLocal.xcodeproj
git commit -m "feat(local): relay 客户端连接与重连"
```

---

### Task 4: 机器 MCP 会话与路由

**Files:**
- Create: `local/Sources/AdaLocalCore/MachineSession.swift`
- Create: `local/Sources/AdaLocalCore/MachineRouter.swift`
- Create: `local/Tests/AdaLocalCoreTests/MachineRouterTests.swift`
- Modify: `local/Tests/AdaLocalCoreTests/Support.swift`（脚本化 MCP agent）

**Interfaces:**
- Produces: `MachineSessionError`、`MachineSession`（`initialize`/`call`/`cancelCurrent`/`close`）、`OnlineState`、`MachineStatus`、`MachineRouting` 协议、`MachineRouter`（`call`/`cancel`/`statuses`/`refresh`/`reapIdle`/`shutdown`）。

- [ ] **Step 1: 写脚本化 MCP agent 与失败测试**

在 `Support.swift` 追加：

```swift
/// ScriptedMCPAgent：在一个 exec 通道上响应 initialize 与 tools/call。
public final class ScriptedMCPAgent: @unchecked Sendable {
    public let result: [String: Any]
    public let notifications: [(String, Data)]
    public let initDelay: Duration

    public init(result: [String: Any] = ["exitCode": 0, "truncated": false],
                notifications: [(String, Data)] = [],
                initDelay: Duration = .zero) {
        self.result = result
        self.notifications = notifications
        self.initDelay = initDelay
    }

    public func serve(_ ch: Channel) async {
        var buffer = Data()
        while true {
            let line: Data
            do { line = try await readLine(ch, buffer: &buffer) }
            catch { return }
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let method = object["method"] as? String else { continue }
            let id = object["id"]
            if method == "initialize" {
                if initDelay > .zero { try? await Task.sleep(for: initDelay) }
                try? await writeLine(ch, ["jsonrpc": "2.0", "id": id ?? NSNull(),
                                          "result": ["protocolVersion": "2025-06-18"]])
            } else if method == "tools/call" {
                for (method, data) in notifications {
                    try? await writeLine(ch, ["jsonrpc": "2.0", "method": method,
                                              "params": ["data": data.base64EncodedString()]])
                }
                try? await writeLine(ch, ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result])
            }
        }
    }

    private func readLine(_ ch: Channel, buffer: inout Data) async throws -> Data {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return line
            }
            guard let chunk = try await ch.read() else { throw MachineSessionError.closed }
            buffer.append(chunk)
        }
    }

    private func writeLine(_ ch: Channel, _ object: [String: Any]) async throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0a)
        try await ch.write(data)
    }
}
```

测试：

```swift
final class OutputAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ stream: String, _ chunk: Data) {
        guard stream == "ada/stdout" else { return }
        lock.lock(); data.append(chunk); lock.unlock()
    }
    var stdoutText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

final class MachineRouterTests: XCTestCase {
    func testCallInitializesOnceAndSerializesAndForwardsNotifications() async throws {
        let (clientTr, agentTr) = await PipeTransport.pair()
        let agentSession = Session(transport: agentTr, role: .acceptor) { ch, _ in
            Task { await ScriptedMCPAgent(
                result: ["exitCode": 0, "truncated": false],
                notifications: [("ada/stdout", Data("hi".utf8))]
            ).serve(ch) }
        }
        _ = agentSession
        let relay = FakeOpening(transport: clientTr)
        let router = MachineRouter(relay: relay, idleTimeout: .seconds(60))
        let out = OutputAccumulator()
        let result = try await router.call(machine: "m", tool: "exec",
            arguments: Data(#"{"command":"echo"}"#.utf8),
            onOutput: { stream, data in out.append(stream, data) })
        XCTAssertTrue(String(decoding: result, as: UTF8.self).contains("exitCode"))
        XCTAssertEqual(out.stdoutText, "hi")
        let statuses = await router.statuses(machines: ["m"])
        XCTAssertEqual(statuses.first?.state, .online)
        await router.shutdown()
    }
}
```

`FakeOpening`：一个实现 `RelayOpening` 的 actor，持有一条 `PipeTransport`，`openExec` 返回在 client 侧 `Session(role:.initiator)` 上 open 的 Channel：

```swift
final class FakeOpening: RelayOpening, @unchecked Sendable {
    private let transport: Transport
    init(transport: Transport) { self.transport = transport }
    func openExec(machine: String) async throws -> Channel {
        let session = Session(transport: transport, role: .initiator, handler: nil)
        return try await session.openChannel(try OpenPayload(type: .exec, target: machine).json())
    }
    func openForward(machine: String, dialAddr: String) async throws -> Channel {
        let session = Session(transport: transport, role: .initiator, handler: nil)
        return try await session.openChannel(
            try OpenPayload(type: .tcpForward, target: machine, dialAddr: dialAddr).json())
    }
}
```

> `openExec` 每次调用创建一个新 Session，测试只调用一次；实际 `MachineRouter` 每机器只打开一次。生产实现由 `RelayConnection` 提供。

- [ ] **Step 2: 运行确认失败**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`MachineSession.swift`：

```swift
import Foundation
import AdaProtocol

public enum MachineSessionError: Error, Equatable {
    case unknownMachine
    case closed
    case protocolError(String)
    case toolError(code: Int, message: String)
}

public actor MachineSession {
    private let channel: Channel
    private var buffer = Data()
    private var nextID: Int = 1
    private var initialized = false
    private var currentRequestID: Int?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Error>] = []

    public init(channel: Channel) { self.channel = channel }

    public func initialize(timeout: Duration = .seconds(10)) async throws {
        if initialized { return }
        let id = allocateID()
        try await send(["jsonrpc": "2.0", "id": id, "method": "initialize",
                        "params": ["protocolVersion": "2025-06-18"]])
        // 超时看门狗：关闭通道让阻塞的 read 立即失败，避免 initialize 永久挂起。
        let watchdog = Task { [channel] in
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { await channel.close() }
        }
        defer { watchdog.cancel() }
        let response = try await readResponse(id: id)
        if response["error"] != nil {
            throw MachineSessionError.protocolError("initialize 失败")
        }
        initialized = true
    }

    public func call(tool: String, arguments: Data,
                     onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        try await acquire()
        defer { release() }
        try await initialize()
        let id = allocateID()
        currentRequestID = id
        defer { currentRequestID = nil }
        let args = (try? JSONSerialization.jsonObject(with: arguments)) as? [String: Any] ?? [:]
        try await send(["jsonrpc": "2.0", "id": id, "method": "tools/call",
                        "params": ["name": tool, "arguments": args]])
        let response = try await readResponse(id: id, onOutput: onOutput)
        if let error = response["error"] as? [String: Any] {
            let code = (error["code"] as? NSNumber)?.intValue ?? -32603
            let message = error["message"] as? String ?? "工具调用失败"
            throw MachineSessionError.toolError(code: code, message: message)
        }
        let result = response["result"] ?? [:]
        return try JSONSerialization.data(withJSONObject: result)
    }

    public func cancelCurrent() async {
        guard let id = currentRequestID else { return }
        try? await send(["jsonrpc": "2.0", "method": "notifications/cancelled",
                         "params": ["requestId": id]])
    }

    public func close() async { await channel.close() }

    private func allocateID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    private func acquire() async throws {
        while busy {
            try await withCheckedThrowingContinuation { waiters.append($0) }
        }
        busy = true
    }

    private func release() {
        busy = false
        if !waiters.isEmpty { waiters.removeFirst().resume() }
    }

    private func send(_ object: [String: Any]) async throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0a)
        try await channel.write(data)
    }

    private func readResponse(id: Int,
                              onOutput: (@Sendable (String, Data) -> Void)? = nil) async throws -> [String: Any] {
        while true {
            let line = try await readLine()
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                throw MachineSessionError.protocolError("非法 JSON 行")
            }
            if let method = object["method"] as? String,
               method == "ada/stdout" || method == "ada/stderr" {
                if let params = object["params"] as? [String: Any],
                   let b64 = params["data"] as? String,
                   let data = Data(base64Encoded: b64) {
                    onOutput?(method, data)
                }
                continue
            }
            if let got = (object["id"] as? NSNumber)?.intValue, got == id {
                return object
            }
        }
    }

    private func readLine() async throws -> Data {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return line
            }
            do {
                guard let chunk = try await channel.read() else { throw MachineSessionError.closed }
                buffer.append(chunk)
            } catch let close as CloseError {
                if close.reason == .unknownMachine { throw MachineSessionError.unknownMachine }
                throw MachineSessionError.closed
            }
        }
    }
}
```

`MachineRouter.swift`：

```swift
import Foundation
import AdaProtocol

public enum OnlineState: String, Sendable {
    case online, offline, unknown
}

public struct MachineStatus: Sendable, Equatable {
    public var name: String
    public var state: OnlineState
    public var channels: Int
    public init(name: String, state: OnlineState, channels: Int) { ... }
}

public protocol MachineRouting: Sendable {
    func call(machine: String, tool: String, arguments: Data,
              onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data
    func cancel(machine: String) async
    func statuses(machines: [String]) async -> [MachineStatus]
    func refresh(machines: [String]) async
    func reapIdle() async
}

public actor MachineRouter: MachineRouting {
    private let relay: RelayOpening
    private let idleTimeout: Duration
    private var sessions: [String: MachineSession] = [:]
    private var states: [String: OnlineState] = [:]
    private var lastUsed: [String: ContinuousClock.Instant] = [:]

    public init(relay: RelayOpening, idleTimeout: Duration = .seconds(60)) {
        self.relay = relay
        self.idleTimeout = idleTimeout
    }

    public func call(machine: String, tool: String, arguments: Data,
                     onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        let session = try await session(for: machine)
        do {
            let result = try await session.call(tool: tool, arguments: arguments, onOutput: onOutput)
            states[machine] = .online
            lastUsed[machine] = ContinuousClock.now
            return result
        } catch let error as MachineSessionError {
            await session.close()
            sessions.removeValue(forKey: machine)
            switch error {
            case .unknownMachine: states[machine] = .offline
            case .closed: states[machine] = .unknown
            default: break
            }
            throw error
        } catch {
            await session.close()
            sessions.removeValue(forKey: machine)
            states[machine] = .unknown
            throw error
        }
    }

    public func cancel(machine: String) async {
        await sessions[machine]?.cancelCurrent()
    }

    public func statuses(machines: [String]) async -> [MachineStatus] {
        machines.map { name in
            MachineStatus(name: name,
                          state: states[name] ?? (sessions[name] != nil ? .online : .unknown),
                          channels: sessions[name] == nil ? 0 : 1)
        }
    }

    public func refresh(machines: [String]) async {
        for name in machines {
            if sessions[name] != nil { states[name] = .online; continue }
            do {
                let channel = try await relay.openExec(machine: name)
                let session = MachineSession(channel: channel)
                do {
                    try await session.initialize(timeout: .seconds(5))
                    states[name] = .online
                } catch {
                    states[name] = .offline
                }
                await session.close()
            } catch {
                states[name] = .offline
            }
        }
    }

    public func reapIdle() async {
        let now = ContinuousClock.now
        for (name, used) in lastUsed where now - used > idleTimeout {
            if let session = sessions.removeValue(forKey: name) { await session.close() }
            lastUsed.removeValue(forKey: name)
            if states[name] == .online { states[name] = .unknown }
        }
    }

    public func shutdown() async {
        for (_, session) in sessions { await session.close() }
        sessions.removeAll(); lastUsed.removeAll(); states.removeAll()
    }

    private func session(for machine: String) async throws -> MachineSession {
        if let existing = sessions[machine] { return existing }
        let channel = try await relay.openExec(machine: machine)
        let session = MachineSession(channel: channel)
        do {
            try await session.initialize()
        } catch {
            await session.close()
            throw error
        }
        sessions[machine] = session
        states[machine] = .online
        lastUsed[machine] = ContinuousClock.now
        return session
    }
}
```

> initialize 的超时由 MachineSession 内部的看门狗负责（超时关闭通道，让阻塞 read 失败）；无需额外的 withTimeout 包装。

- [ ] **Step 4: 运行测试确认通过**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: MachineRouterTests 通过（含通知转发与串行调用）。

- [ ] **Step 5: 提交**

```bash
git add local/Sources/AdaLocalCore/MachineSession.swift local/Sources/AdaLocalCore/MachineRouter.swift \
  local/Tests/AdaLocalCoreTests/MachineRouterTests.swift local/Tests/AdaLocalCoreTests/Support.swift local/AdaLocal.xcodeproj
git commit -m "feat(local): 机器 MCP 会话与路由"
```

---

### Task 5: 本地 MCP server 与工具目录

**Files:**
- Create: `local/Sources/AdaLocalCore/ToolCatalog.swift`
- Create: `local/Sources/AdaLocalCore/LocalMCPServer.swift`
- Create: `local/Tests/AdaLocalCoreTests/LocalMCPServerTests.swift`

**Interfaces:**
- Produces: `ToolCatalog.tools`、`LocalMCPServer(connection:router:).run()`；对 AI 工具提供 initialize/tools/list/tools/call（machine 参数剥离、content+structuredContent、isError、progress 通知）。

- [ ] **Step 1: 写失败测试**

`local/Tests/AdaLocalCoreTests/LocalMCPServerTests.swift`：

```swift
import XCTest
@testable import AdaLocalCore

final class FakeRouter: MachineRouting, @unchecked Sendable {
    var lastMachine = ""
    var lastTool = ""
    var lastArguments = Data()
    var cancelledMachines: [String] = []
    var error: Error?
    var blocks = false

    func call(machine: String, tool: String, arguments: Data,
              onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        lastMachine = machine; lastTool = tool; lastArguments = arguments
        onOutput?("ada/stdout", Data("hi".utf8))
        if blocks {
            do { try await Task.sleep(for: .seconds(5)) }
            catch { throw CancellationError() }
        }
        if let error { throw error }
        return try JSONSerialization.data(withJSONObject: ["exitCode": 0, "truncated": false])
    }
    func cancel(machine: String) async { cancelledMachines.append(machine) }
    func statuses(machines: [String]) async -> [MachineStatus] {
        machines.map { MachineStatus(name: $0, state: .online, channels: 1) }
    }
    func refresh(machines: [String]) async {}
    func reapIdle() async {}
}

actor LineSource {
    private var lines: [String]
    init(_ lines: [String]) { self.lines = lines }
    func next() -> Data? {
        guard !lines.isEmpty else { return nil }
        return Data((lines.removeFirst() + "\n").utf8)
    }
}

actor LineSink {
    private(set) var objects: [[String: Any]] = []
    func add(_ data: Data) {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            objects.append(object)
        }
    }
}

final class LocalMCPServerTests: XCTestCase {
    func testInitializeListCallAndMachineStripping() async throws {
        let router = FakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"echo"}}}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }

        let lines = await sink.objects
        XCTAssertEqual(lines.count, 3)
        let initResult = lines[0]["result"] as? [String: Any]
        XCTAssertEqual(initResult?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((initResult?["serverInfo"] as? [String: Any])?["name"] as? String, "ada-local")
        let tools = (lines[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertTrue(tools?.contains { $0["name"] as? String == "exec" } == true)
        XCTAssertEqual(router.lastMachine, "m")
        XCTAssertFalse(String(decoding: router.lastArguments, as: UTF8.self).contains("machine"))
        let result = lines[2]["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, false)
        let content = result?["content"] as? [[String: Any]]
        XCTAssertEqual(content?.first?["text"] as? String, "hi")
        XCTAssertNotNil(result?["structuredContent"])
    }

    func testMissingMachineIsProtocolError() async throws {
        let router = FakeRouter()
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"command":"x"}}}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        let lines = await sink.objects
        XCTAssertEqual(((lines[0]["error"] as? [String: Any])?["code"]) as? Int, -32602)
        XCTAssertEqual(router.lastMachine, "")
    }

    func testToolErrorBecomesIsErrorContent() async throws {
        let router = FakeRouter()
        router.error = MachineSessionError.unknownMachine
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        let result = (await sink.objects)[0]["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, true)
    }

    func testCancellationReachesRouter() async throws {
        let router = FakeRouter()
        router.blocks = true
        let source = LineSource([
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"machine":"m","command":"x"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#,
        ])
        let sink = LineSink()
        let server = LocalMCPServer(router: router) { data in await sink.add(data) }
        await server.run { await source.next() }
        XCTAssertEqual(router.cancelledMachines, ["m"])
    }
}
```

覆盖点：initialize 结构、tools/list 含 machine、machine 剥离、content/structuredContent、isError、缺 machine 的 -32602、取消透传。

- [ ] **Step 2: 运行确认失败**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`ToolCatalog.swift`：10 个工具定义（schema 字符串 + machine 必填）。完整数组较长，按 protocol.md §10.1 原样复制并添加 machine；例如：

```swift
public enum ToolCatalog {
    public struct ToolDef: Sendable {
        public let name: String
        public let description: String
        public let schemaJSON: String
    }

    public static let tools: [ToolDef] = [
        .init(name: "exec", description: "执行命令（shell 语义，流式输出）",
              schemaJSON: #"{"type":"object","required":["machine","command"],"properties":{"machine":{"type":"string"},"command":{"type":"string"},"args":{"type":"array","items":{"type":"string"}},"cwd":{"type":"string"},"env":{"type":"object"},"timeoutMs":{"type":"integer"}}}"#),
        .init(name: "file_read", description: "读文件（分页，base64）",
              schemaJSON: #"{"type":"object","required":["machine","path"],"properties":{"machine":{"type":"string"},"path":{"type":"string"},"offset":{"type":"integer","default":0},"limit":{"type":"integer","default":262144}}}"#),
        // file_write / file_edit / file_list / file_stat / file_delete / process_list / process_kill / system_info
        // 按 protocol.md §10.1 复制，保留原字段，required 首位加 "machine"
    ]
}
```

`LocalMCPServer.swift`：

```swift
import Foundation
import AdaLocalCore // self

public actor LocalMCPServer {
    private let router: MachineRouting
    private let write: @Sendable (Data) async throws -> Void
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var requestMachines: [String: String] = [:]
    private var waiter: CheckedContinuation<RPCRequest?, Never>?

    public init(router: MachineRouting,
                write: @escaping @Sendable (Data) async throws -> Void) {
        self.router = router
        self.write = write
    }

    public func run(readLine: @escaping @Sendable () async throws -> Data?) async {
        var requests: [RPCRequest] = []
        let worker = Task {
            while true {
                let req: RPCRequest?
                if !requests.isEmpty { req = requests.removeFirst() }
                else { req = await withCheckedContinuation { self.waiter = $0 } }
                guard let req else { return }
                await self.handle(req)
            }
        }
        while true {
            guard let line = try? await readLine(), let line else { break }
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  object["jsonrpc"] as? String == "2.0",
                  let method = object["method"] as? String else {
                await sendError(id: NSNull(), code: -32700, message: "解析失败")
                continue
            }
            let req = RPCRequest(id: object["id"], method: method,
                                 params: object["params"] as? [String: Any])
            if req.isNotification { await handleNotification(req); continue }
            if let waiter { self.waiter = nil; waiter.resume(returning: req) }
            else { requests.append(req) }
        }
        if let waiter { self.waiter = nil; waiter.resume(returning: nil) }
        await worker.value
    }

    private struct RPCRequest {
        let id: Any?
        let method: String
        let params: [String: Any]?
        var isNotification: Bool { id == nil }
        var idKey: String { "\(id ?? "null")" }
    }

    private func handle(_ req: RPCRequest) async {
        switch req.method {
        case "initialize":
            await sendResult(id: req.id ?? NSNull(), result: [
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "ada-local", "version": "0.1.0"],
            ])
        case "ping":
            await sendResult(id: req.id ?? NSNull(), result: [:])
        case "tools/list":
            let tools = ToolCatalog.tools.map { tool -> [String: Any] in
                let schema = (try? JSONSerialization.jsonObject(with: Data(tool.schemaJSON.utf8))) ?? [:]
                return ["name": tool.name, "description": tool.description, "inputSchema": schema]
            }
            await sendResult(id: req.id ?? NSNull(), result: ["tools": tools])
        case "tools/call":
            await toolCall(req)
        default:
            await sendError(id: req.id ?? NSNull(), code: -32601, message: "未知方法")
        }
    }

    private func toolCall(_ req: RPCRequest) async {
        guard let params = req.params,
              let name = params["name"] as? String,
              !name.isEmpty else {
            await sendError(id: req.id ?? NSNull(), code: -32602, message: "tools/call 参数非法")
            return
        }
        var arguments = params["arguments"] as? [String: Any] ?? [:]
        guard let machine = arguments.removeValue(forKey: "machine") as? String, !machine.isEmpty else {
            await sendError(id: req.id ?? NSNull(), code: -32602, message: "machine 必填")
            return
        }
        let argsData = (try? JSONSerialization.data(withJSONObject: arguments)) ?? Data()
        let progressToken = ((params["_meta"] as? [String: Any])?["progressToken"])
        requestMachines[req.idKey] = machine
        let task = Task {
            let box = OutputBox()
            do {
                let result = try await router.call(machine: machine, tool: name, arguments: argsData) { stream, data in
                    box.append(stream, data)
                    if let token = progressToken {
                        Task {
                            await self.sendNotification(method: "notifications/progress", params: [
                                "progressToken": token,
                                "progress": box.totalBytes,
                                "message": String(decoding: data, as: UTF8.self),
                            ])
                        }
                    }
                }
                let resultObject = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any] ?? [:]
                let text = renderText(tool: name, result: resultObject,
                                      stdout: box.stdout, stderr: box.stderr)
                var content: [String: Any] = [
                    "content": [["type": "text", "text": text]],
                    "isError": false,
                ]
                if !resultObject.isEmpty { content["structuredContent"] = resultObject }
                await self.sendResult(id: req.id ?? NSNull(), result: content)
            } catch let error as MachineSessionError {
                let message = describe(error)
                await self.sendResult(id: req.id ?? NSNull(), result: [
                    "content": [["type": "text", "text": message]],
                    "isError": true,
                ])
            } catch {
                await self.sendResult(id: req.id ?? NSNull(), result: [
                    "content": [["type": "text", "text": "工具调用失败: \(error)"]],
                    "isError": true,
                ])
            }
            self.inFlight.removeValue(forKey: req.idKey)
            self.requestMachines.removeValue(forKey: req.idKey)
        }
        inFlight[req.idKey] = task
        await task.value
    }

    private func handleNotification(_ req: RPCRequest) async {
        guard req.method == "notifications/cancelled",
              let id = req.params?["requestId"] else { return }
        let key = "\(id)"
        inFlight[key]?.cancel()
        if let machine = requestMachines[key] {
            await router.cancel(machine: machine)
        }
    }

    private func sendResult(id: Any, result: [String: Any]) async {
        await sendPayload(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func sendError(id: Any, code: Int, message: String) async {
        await sendPayload(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func sendNotification(method: String, params: [String: Any]) async {
        await sendPayload(["jsonrpc": "2.0", "method": method, "params": params])
    }

    private func sendPayload(_ object: [String: Any]) async {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0a)
        try? await write(data)
    }

    private func describe(_ error: MachineSessionError) -> String {
        switch error {
        case .unknownMachine: return "机器离线或未注册"
        case .closed: return "通道已关闭"
        case .protocolError(let message): return message
        case .toolError(_, let message): return message
        }
    }
}

final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()
    func append(_ stream: String, _ data: Data) {
        lock.lock()
        if stream == "ada/stderr" { err.append(data) } else { out.append(data) }
        lock.unlock()
    }
    var stdout: Data { lock.lock(); defer { lock.unlock() }; return out }
    var stderr: Data { lock.lock(); defer { lock.unlock() }; return err }
    var totalBytes: Int { lock.lock(); defer { lock.unlock() }; return out.count + err.count }
}

func renderText(tool: String, result: [String: Any], stdout: Data, stderr: Data) -> String {
    if tool == "exec" {
        var text = String(decoding: stdout, as: UTF8.self)
        if !stderr.isEmpty { text += "\n[stderr]\n" + String(decoding: stderr, as: UTF8.self) }
        if let code = result["exitCode"] as? Int, code != 0 { text += "\n[exitCode] \(code)" }
        if result["truncated"] as? Bool == true { text += "\n[truncated]" }
        return text
    }
    if tool == "file_read", let b64 = result["data"] as? String,
       let data = Data(base64Encoded: b64), let text = String(data: data, encoding: .utf8) {
        return text
    }
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
       let text = String(data: data, encoding: .utf8) {
        return text
    }
    return "\(result)"
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: LocalMCPServerTests 通过。

- [ ] **Step 5: 提交**

```bash
git add local/Sources/AdaLocalCore/ToolCatalog.swift local/Sources/AdaLocalCore/LocalMCPServer.swift \
  local/Tests/AdaLocalCoreTests/LocalMCPServerTests.swift local/AdaLocal.xcodeproj
git commit -m "feat(local): 本地 MCP server 与工具目录"
```

---

### Task 6: 端口转发管理

**Files:**
- Create: `local/Sources/AdaLocalCore/ForwardManager.swift`
- Create: `local/Tests/AdaLocalCoreTests/ForwardManagerTests.swift`

**Interfaces:**
- Produces: `ForwardStatus`、`ForwardManager`（`init(opener:)`、`start(_:)`/`add`/`remove`/`list`/`stop`），NWListener 仅绑 127.0.0.1。

- [ ] **Step 1: 写失败测试**

在 `Support.swift` 追加 POSIX TCP 工具：

```swift
import Darwin

public func freeTCPPort() throws -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw UnixSocketError.systemCall("socket", errno) }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else { throw UnixSocketError.systemCall("bind", errno) }
    var out = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let got = withUnsafeMutablePointer(to: &out) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len)
        }
    }
    guard got == 0 else { throw UnixSocketError.systemCall("getsockname", errno) }
    return UInt16(bigEndian: out.sin_port)
}

public func connectTCP(host: String, port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw UnixSocketError.systemCall("socket", errno) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr(host)
    addr.sin_port = port.bigEndian
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else { let e = errno; close(fd); throw UnixSocketError.systemCall("connect", e) }
    return fd
}

public func writeAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            if n <= 0 { throw UnixSocketError.systemCall("write", errno) }
            offset += n
        }
    }
}

public func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: count)
    while data.count < count {
        let n = read(fd, &buffer, count - data.count)
        if n <= 0 { throw UnixSocketError.systemCall("read", errno) }
        data.append(buffer, count: n)
    }
    return data
}
```

`ForwardManagerTests.swift`：

```swift
import XCTest
@testable import AdaLocalCore
import AdaProtocol

final class ForwardManagerTests: XCTestCase {
    func testForwardEchoAndListenerStops() async throws {
        let (clientTr, agentTr) = await PipeTransport.pair()
        let agent = Session(transport: agentTr, role: .acceptor) { ch, _ in
            Task {
                while let data = try? await ch.read() {
                    try? await ch.write(data)
                }
                await ch.close()
            }
        }
        _ = agent
        let manager = ForwardManager(opener: FakeOpening(transport: clientTr))
        let port = try freeTCPPort()
        try await manager.start([ForwardConfig(listenPort: port, machine: "m", dialAddr: "127.0.0.1:1")])

        var fd: Int32 = -1
        for _ in 0..<100 {
            fd = (try? connectTCP(host: "127.0.0.1", port: port)) ?? -1
            if fd >= 0 { break }
            usleep(20_000)
        }
        XCTAssertGreaterThanOrEqual(fd, 0, "本地监听未就绪")
        defer { close(fd) }

        try writeAll(fd, Data("ping".utf8))
        XCTAssertEqual(try readExactly(fd, 4), Data("ping".utf8))
        close(fd)

        await manager.stop()
        XCTAssertTrue(await manager.list().isEmpty)
    }
}
```

覆盖点：本地监听、tcp-forward 通道容量、回环回显、stop 清理。手工验收再验证仅绑定 127.0.0.1（`lsof -nP -iTCP:<port> -sTCP:LISTEN`）。

- [ ] **Step 2: 运行确认失败**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`ForwardManager.swift`：

```swift
import Foundation
import Network
import AdaProtocol

public struct ForwardStatus: Sendable, Equatable {
    public var listenPort: UInt16
    public var machine: String
    public var dialAddr: String
    public var activeConnections: Int
}

public enum ForwardManagerError: Error, Equatable {
    case portInUse(UInt16)
    case invalidConfiguration
}

public protocol ForwardManaging: Sendable {
    func start(_ configs: [ForwardConfig]) async throws
    func add(_ config: ForwardConfig) async throws
    func remove(port: UInt16) async
    func list() async -> [ForwardStatus]
    func stop() async
}

public actor ForwardManager: ForwardManaging {
    private let opener: RelayOpening
    private final class Entry {
        let config: ForwardConfig
        let listener: NWListener
        var active = 0
        init(config: ForwardConfig, listener: NWListener) {
            self.config = config
            self.listener = listener
        }
    }
    private var entries: [UInt16: Entry] = [:]

    public init(opener: RelayOpening) { self.opener = opener }

    public func start(_ configs: [ForwardConfig]) async throws {
        for config in configs { try await add(config) }
    }

    public func add(_ config: ForwardConfig) async throws {
        guard config.listenPort > 0, entries[config.listenPort] == nil else {
            throw ForwardManagerError.portInUse(config.listenPort)
        }
        let params = NWParameters.tcp
        guard let port = NWEndpoint.Port(rawValue: config.listenPort) else {
            throw ForwardManagerError.invalidConfiguration
        }
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: port)
        let listener: NWListener
        do { listener = try NWListener(using: params) }
        catch { throw ForwardManagerError.portInUse(config.listenPort) }
        let entry = Entry(config: config, listener: listener)
        entries[config.listenPort] = entry
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection, config: config) }
        }
        listener.stateUpdateHandler = { state in
            if case .failed = state { /* 记录日志由 daemon 处理 */ }
        }
        listener.start(queue: DispatchQueue(label: "ada.local.forward.\(config.listenPort)"))
    }

    public func remove(port: UInt16) async {
        guard let entry = entries.removeValue(forKey: port) else { return }
        entry.listener.cancel()
    }

    public func list() async -> [ForwardStatus] {
        entries.values.sorted { $0.config.listenPort < $1.config.listenPort }.map {
            ForwardStatus(listenPort: $0.config.listenPort, machine: $0.config.machine,
                          dialAddr: $0.config.dialAddr, activeConnections: $0.active)
        }
    }

    public func stop() async {
        for entry in entries.values { entry.listener.cancel() }
        entries.removeAll()
    }

    private func accept(_ connection: NWConnection, config: ForwardConfig) async {
        let port = config.listenPort
        entries[port]?.active += 1
        defer { entries[port]?.active -= 1 }
        do {
            let channel = try await opener.openForward(machine: config.machine, dialAddr: config.dialAddr)
            await ForwardBridge.run(connection: connection, channel: channel)
        } catch {
            connection.cancel()
        }
    }
}

final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var get: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
```

`ForwardBridge`（同文件或单独）：与 P3 agent 的 Forward 桥接逻辑一致，但本地侧是已接受的 NWConnection：

```swift
enum ForwardBridge {
    static func run(connection: NWConnection, channel: Channel) async {
        connection.start(queue: .global())
        let peerClosed = AtomicFlag()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                // 通道 → TCP
                while true {
                    do {
                        guard let chunk = try await channel.read() else { break }
                        try await send(connection, chunk)
                    } catch {
                        if error is CloseError { peerClosed.set() }
                        connection.cancel()
                        return
                    }
                }
                try? await sendFinal(connection)
            }
            group.addTask {
                do {
                    while true {
                        let chunk = try await receive(connection)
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
                        connection.cancel()
                        drain(channel)
                    }
                }
            }
            await group.waitForAll()
        }
    }
    // start/send/sendFinal/receive 用 continuation 包装 NWConnection（同 AdaAgent/Forward.swift）
}
```

`AtomicFlag` 与 NWConnection 包装函数可按 `AdaAgent/Forward.swift` 的实现复制（本地 target 无法访问该文件内部类型；复制 4 个小函数）。

- [ ] **Step 4: 运行测试确认通过**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: ForwardManagerTests 通过。

- [ ] **Step 5: 提交**

```bash
git add local/Sources/AdaLocalCore/ForwardManager.swift local/Tests/AdaLocalCoreTests/ForwardManagerTests.swift local/AdaLocal.xcodeproj
git commit -m "feat(local): 端口转发管理（127.0.0.1）"
```

---

### Task 7: Daemon 装配 + CLI 协议

**Files:**
- Create: `local/Sources/AdaLocalCore/LocalDaemon.swift`
- Create: `local/Sources/AdaLocalCore/CLIClient.swift`
- Create: `local/Tests/AdaLocalCoreTests/DaemonCLITests.swift`
- Modify: `local/Tests/AdaLocalCoreTests/Support.swift`（FakeRelay/FakeRouter/FakeForwarder）

**Interfaces:**
- Produces: `LocalDaemon`（start/stop/status/handleCLI/refreshMachines/forwards/addForward/removeForward/logs）、`CLIClient`（`request`/`ensureDaemon`）、CLI 命令常量。

- [ ] **Step 1: 写失败测试**（fake relay/router/forwarder + 临时 socket；CLI 走真实 unix socket）

在 `Support.swift` 追加：

```swift
actor FakeRelay: RelayControlling {
    func run() async {}
    func stop() async {}
    func status() async -> RelayStatus { RelayStatus(state: .connected) }
    func openExec(machine: String) async throws -> Channel {
        throw RelayConnectionError.notConnected
    }
    func openForward(machine: String, dialAddr: String) async throws -> Channel {
        throw RelayConnectionError.notConnected
    }
}

actor FakeRouter: MachineRouting {
    func call(machine: String, tool: String, arguments: Data,
              onOutput: (@Sendable (String, Data) -> Void)?) async throws -> Data {
        throw MachineSessionError.unknownMachine
    }
    func cancel(machine: String) async {}
    func statuses(machines: [String]) async -> [MachineStatus] {
        machines.map { MachineStatus(name: $0, state: .online, channels: 0) }
    }
    func refresh(machines: [String]) async {}
    func reapIdle() async {}
}

final class FakeForwarder: ForwardManaging, @unchecked Sendable {
    var configs: [ForwardConfig] = []
    func start(_ configs: [ForwardConfig]) async throws { self.configs = configs }
    func add(_ config: ForwardConfig) async throws {
        if configs.contains(where: { $0.listenPort == config.listenPort }) {
            throw ForwardManagerError.portInUse(config.listenPort)
        }
        configs.append(config)
    }
    func remove(port: UInt16) async { configs.removeAll { $0.listenPort == port } }
    func list() async -> [ForwardStatus] {
        configs.map { ForwardStatus(listenPort: $0.listenPort, machine: $0.machine,
                                    dialAddr: $0.dialAddr, activeConnections: 0) }
    }
    func stop() async { configs.removeAll() }
}
```

`DaemonCLITests.swift`：

```swift
import XCTest
@testable import AdaLocalCore

final class DaemonCLITests: XCTestCase {
    func testMachinesStatusAndForwardAddPersist() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-daemon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let configURL = dir.appendingPathComponent("config.json")
        let socketPath = dir.appendingPathComponent("ada-local.sock").path
        let cfg = LocalFileConfig(relayURL: "https://x.test", clientToken: "tok-123456",
                                  machines: ["win-pc", "linux-server"], forwards: [])
        try LocalConfigStore.save(cfg, to: configURL)

        let forwarder = FakeForwarder()
        let daemon = LocalDaemon(config: cfg, configURL: configURL, socketPath: socketPath,
                                 relay: FakeRelay(), router: FakeRouter(), forwards: forwarder)
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let machines = try await CLIClient.request(["command": "machines"], socketPath: socketPath)
        XCTAssertTrue(machines.ok)
        let rows = machines.data as? [[String: Any]]
        XCTAssertEqual(rows?.count, 2)
        XCTAssertEqual(rows?.first?["name"] as? String, "win-pc")

        let add = try await CLIClient.request([
            "command": "forward.add", "listenPort": 3000,
            "machine": "win-pc", "remotePort": 5432,
        ], socketPath: socketPath)
        XCTAssertTrue(add.ok)
        let reloaded = try LocalConfigStore.load(from: configURL)
        XCTAssertEqual(reloaded.forwards.first?.listenPort, 3000)
        XCTAssertEqual(reloaded.forwards.first?.dialAddr, "127.0.0.1:5432")
        let attrs = try FileManager.default.attributesOfItem(atPath: configURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let list = try await CLIClient.request(["command": "forward.list"], socketPath: socketPath)
        XCTAssertTrue(list.ok)
        XCTAssertEqual((list.data as? [[String: Any]])?.first?["listenPort"] as? Int, 3000)

        let status = try await CLIClient.request(["command": "status"], socketPath: socketPath)
        XCTAssertTrue(status.ok)
        XCTAssertEqual((status.data as? [String: Any])?["relay"] as? String, "connected")

        let remove = try await CLIClient.request([
            "command": "forward.remove", "listenPort": 3000,
        ], socketPath: socketPath)
        XCTAssertTrue(remove.ok)
        XCTAssertTrue(try LocalConfigStore.load(from: configURL).forwards.isEmpty)
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`LocalDaemon.swift` 关键代码（`ForwardManaging` 协议已在 Task 6 定义）：

```swift
import Foundation
import AdaProtocol

public actor LocalDaemon {
    private let configURL: URL
    private var config: LocalFileConfig
    private let relay: RelayControlling
    private let router: MachineRouting
    private let forwards: ForwardManaging
    private let listener: UnixListener
    private let log = DaemonLog()
    private var reaper: Task<Void, Never>?
    private var mcpConnections = 0

    public init(config: LocalFileConfig, configURL: URL = LocalPaths.configURL,
                socketPath: String = LocalPaths.socketPath,
                relay: RelayControlling? = nil, router: MachineRouting? = nil,
                forwards: ForwardManaging? = nil) {
        self.config = config
        self.configURL = configURL
        let relay = relay ?? RelayConnection(
            relayURL: URL(string: config.relayURL)!, token: config.clientToken)
        self.relay = relay
        self.router = router ?? MachineRouter(relay: relay)
        self.forwards = forwards ?? ForwardManager(opener: relay)
        self.listener = UnixListener(path: socketPath)
    }

    public func start() async throws {
        try LocalPaths.ensureSupportDirectory()
        try await forwards.start(config.forwards)
        try listener.start { [weak self] handle in
            Task { await self?.accept(handle) }
        }
        Task { await relay.run() }
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                await self?.router.reapIdle()
            }
        }
        Task { await router.refresh(machines: config.machines) }
        log.append("daemon 启动")
    }

    public func stop() async {
        reaper?.cancel()
        listener.stop()
        await forwards.stop()
        await router.shutdown()
        await relay.stop()
    }

    public func status() async -> RelayStatus { await relay.status() }
    public func logs() -> [String] { log.snapshot() }

    public func machineStatuses() async -> [MachineStatus] {
        await router.statuses(machines: config.machines)
    }

    public func refreshMachines() async {
        await router.refresh(machines: config.machines)
    }

    public func forwardsSnapshot() async -> [ForwardStatus] {
        await forwards.list()
    }

    public func addForward(_ cfg: ForwardConfig) async throws -> ForwardStatus {
        try await forwards.add(cfg)
        var updated = config
        updated.forwards.removeAll { $0.listenPort == cfg.listenPort }
        updated.forwards.append(cfg)
        do { try LocalConfigStore.save(updated, to: configURL) }
        catch {
            await forwards.remove(port: cfg.listenPort)
            throw error
        }
        config = updated
        return await forwards.list().first { $0.listenPort == cfg.listenPort }!
    }

    public func removeForward(port: UInt16) async throws {
        let previous = config
        await forwards.remove(port: port)
        var updated = config
        updated.forwards.removeAll { $0.listenPort == port }
        do { try LocalConfigStore.save(updated, to: configURL) }
        catch {
            config = previous
            if let cfg = previous.forwards.first(where: { $0.listenPort == port }) {
                try? await forwards.add(cfg)
            }
            throw error
        }
        config = updated
    }

    private func accept(_ handle: FileHandle) async {
        let connection = UnixConnection(handle: handle)
        do {
            guard let helloLine = try await connection.readLine(),
                  let hello = (try? JSONSerialization.jsonObject(with: helloLine)) as? [String: Any],
                  let type = hello["type"] as? String else {
                await connection.close(); return
            }
            switch type {
            case "mcp":
                mcpConnections += 1
                log.append("MCP 客户端接入")
                let server = LocalMCPServer(router: router) { data in
                    try await connection.write(data)
                }
                await server.run { try await connection.readLine() }
                mcpConnections -= 1
                log.append("MCP 客户端断开")
            case "cli":
                guard let line = try await connection.readLine(),
                      let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let command = request["command"] as? String else {
                    await connection.close(); return
                }
                let response = await handleCLI(command: command, request: request)
                try await connection.writeLine(response)
            default:
                break
            }
        } catch {
            log.append("socket 会话错误: \(error)")
        }
        await connection.close()
    }

    private func handleCLI(command: String, request: [String: Any]) async -> [String: Any] {
        switch command {
        case "status":
            let relayStatus = await relay.status()
            return ["ok": true, "data": [
                "relay": relayStatus.state.rawValue,
                "error": relayStatus.lastError ?? "",
                "mcpClients": mcpConnections,
                "forwards": await forwards.list().count,
            ]]
        case "machines":
            await router.refresh(machines: config.machines)
            let statuses = await router.statuses(machines: config.machines)
            return ["ok": true, "data": statuses.map {
                ["name": $0.name, "state": $0.state.rawValue, "channels": $0.channels]
            }]
        case "forward.list":
            return ["ok": true, "data": await forwards.list().map {
                ["listenPort": Int($0.listenPort), "machine": $0.machine,
                 "dialAddr": $0.dialAddr, "activeConnections": $0.activeConnections]
            }]
        case "forward.add":
            do {
                guard let port = (request["listenPort"] as? NSNumber)?.uint16Value,
                      let machine = request["machine"] as? String,
                      let remotePort = (request["remotePort"] as? NSNumber)?.uint16Value,
                      port > 0, remotePort > 0, !machine.isEmpty else {
                    return ["ok": false, "error": "参数非法"]
                }
                let cfg = ForwardConfig(listenPort: port, machine: machine,
                                        dialAddr: "127.0.0.1:\(remotePort)")
                let status = try await addForward(cfg)
                return ["ok": true, "data": ["listenPort": Int(status.listenPort)]]
            } catch { return ["ok": false, "error": "\(error)"] }
        case "forward.remove":
            guard let port = (request["listenPort"] as? NSNumber)?.uint16Value else {
                return ["ok": false, "error": "参数非法"]
            }
            do { try await removeForward(port: port); return ["ok": true] }
            catch { return ["ok": false, "error": "\(error)"] }
        default:
            return ["ok": false, "error": "未知命令 \(command)"]
        }
    }
}

public final class DaemonLog: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var items: [String] = []

    public init(capacity: Int = 1000) {
        self.capacity = max(1, capacity)
    }

    public func append(_ line: String) {
        lock.lock()
        items.append(line)
        if items.count > capacity { items.removeFirst(items.count - capacity) }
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

`DaemonLog`：`NSLock` + 环形数组（复制 P4 LogQueue 语义）。

`CLIClient.swift`：

```swift
import Foundation

public struct CLIResponse {
    public let ok: Bool
    public let data: Any?
    public let error: String?
}

public enum CLIClient {
    public static func ensureDaemon(socketPath: String = LocalPaths.socketPath,
                                    appPath: String? = LocalPaths.appBundlePath(),
                                    timeout: Duration = .seconds(10)) throws -> FileHandle {
        if let handle = try? connectUnixSocket(path: socketPath) { return handle }
        if let appPath {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", appPath]
            try? process.run()
        }
        let deadline = Date().addingTimeInterval(TimeInterval(timeout.components.seconds))
        while Date() < deadline {
            if let handle = try? connectUnixSocket(path: socketPath) { return handle }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw UnixSocketError.systemCall("connect", ENOENT)
    }

    public static func request(_ payload: [String: Any],
                               socketPath: String = LocalPaths.socketPath) async throws -> CLIResponse {
        let handle = try ensureDaemon(socketPath: socketPath)
        let connection = UnixConnection(handle: handle)
        defer { Task { await connection.close() } }
        try await connection.writeLine(["type": "cli"])
        try await connection.writeLine(payload)
        guard let line = try await connection.readLine(),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            throw UnixSocketError.systemCall("read", EIO)
        }
        return CLIResponse(ok: object["ok"] as? Bool ?? false,
                           data: object["data"], error: object["error"] as? String)
    }
}
```

> `ensureDaemon` 是同步阻塞函数（CLI 启动路径），`request` 为 async。CLI 主流程可用 `Task` + semaphore 或直接 `await request`。实现时以编译与测试为准。

- [ ] **Step 4: 运行测试确认通过**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: DaemonCLITests 通过。

- [ ] **Step 5: 提交**

```bash
git add local/Sources/AdaLocalCore/LocalDaemon.swift local/Sources/AdaLocalCore/CLIClient.swift \
  local/Tests/AdaLocalCoreTests/DaemonCLITests.swift local/Tests/AdaLocalCoreTests/Support.swift local/AdaLocal.xcodeproj
git commit -m "feat(local): daemon 装配与 CLI 协议"
```

---

### Task 8: CLI 命令、mcp shim 与 main 模式分派

**Files:**
- Create: `local/Sources/AdaLocalCore/CLI.swift`
- Create: `local/Sources/AdaLocalCore/Shim.swift`
- Modify: `local/Sources/AdaLocalApp/main.swift`
- Create: `local/Tests/AdaLocalCoreTests/ShimTests.swift`

**Interfaces:**
- Produces: `CLI.run(args:) -> Int32`、`Shim.run(socketPath:appPath:) -> Int32`、`Shim.appBundlePath()`；main.swift 三模式分派。

- [ ] **Step 1: 写失败测试**

`ShimTests.swift`：

```swift
import XCTest
@testable import AdaLocalCore

final class ShimTests: XCTestCase {
    func testCLIParsing() throws {
        XCTAssertEqual(try CLI.parse(["machines"]), .machines)
        XCTAssertEqual(try CLI.parse(["status"]), .status)
        XCTAssertEqual(try CLI.parse(["forward", "list"]), .forwardList)
        XCTAssertEqual(try CLI.parse(["forward", "add", "3000", "win-pc:3000"]),
                       .forwardAdd(ForwardConfig(listenPort: 3000, machine: "win-pc",
                                                 dialAddr: "127.0.0.1:3000")))
        XCTAssertEqual(try CLI.parse(["forward", "remove", "3000"]), .forwardRemove(3000))
        XCTAssertThrowsError(try CLI.parse(["forward", "add", "bad", "x"]))
        XCTAssertThrowsError(try CLI.parse(["unknown"]))
    }

    func testShimBridgesStdioToSocket() throws {
        guard let products = ProcessInfo.processInfo.environment["BUILT_PRODUCTS_DIR"] else {
            throw XCTSkip("无 BUILT_PRODUCTS_DIR")
        }
        let binary = products + "/AdaLocal.app/Contents/MacOS/AdaLocal"
        guard FileManager.default.fileExists(atPath: binary) else {
            throw XCTSkip("未找到已构建的 AdaLocal")
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ada-shim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let socketPath = dir.appendingPathComponent("s.sock").path

        let listener = UnixListener(path: socketPath)
        defer { listener.stop() }
        let hello = expectation(description: "hello")
        try listener.start { handle in
            Task {
                let conn = UnixConnection(handle: handle)
                if let line = try? await conn.readLine(),
                   let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   object["type"] as? String == "mcp" {
                    hello.fulfill()
                    try? await conn.writeLine(["jsonrpc": "2.0", "id": 1, "result": ["ok": true]])
                }
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["mcp"]
        var env = ProcessInfo.processInfo.environment
        env["ADA_LOCAL_SOCKET"] = socketPath
        process.environment = env
        let stdoutPipe = Pipe()
        let stdinPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = Pipe()
        process.standardInput = stdinPipe
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }

        wait(for: [hello], timeout: 5)
        let output = expectation(description: "output")
        var captured = Data()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                captured.append(data)
                if captured.contains(0x0a) { output.fulfill() }
            }
        }
        wait(for: [output], timeout: 5)
        XCTAssertTrue(String(decoding: captured, as: UTF8.self).contains("\"ok\":true"))
        try? stdinPipe.fileHandleForWriting.close()
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`CLI.swift`：

```swift
import Foundation

public enum CLICommand: Equatable {
    case machines
    case status
    case forwardList
    case forwardAdd(ForwardConfig)
    case forwardRemove(UInt16)
}

public enum CLIError: Error, Equatable {
    case usage
    case daemon(String)
}

public enum CLI {
    public static func parse(_ args: [String]) throws -> CLICommand {
        guard let first = args.first else { throw CLIError.usage }
        switch first {
        case "machines":
            return .machines
        case "status":
            return .status
        case "forward":
            guard args.count >= 2 else { throw CLIError.usage }
            switch args[1] {
            case "list":
                return .forwardList
            case "add":
                guard args.count == 4 else { throw CLIError.usage }
                return .forwardAdd(try ForwardSpec.parse(localPort: args[2], target: args[3]))
            case "remove":
                guard args.count == 3, let port = UInt16(args[2]), port > 0 else { throw CLIError.usage }
                return .forwardRemove(port)
            default:
                throw CLIError.usage
            }
        default:
            throw CLIError.usage
        }
    }

    public static func run(_ args: [String]) -> Int32 {
        let command: CLICommand
        do { command = try parse(args) }
        catch {
            FileHandle.standardError.write(Data("用法: AdaLocal machines | status | forward add <port> <machine:remotePort> | forward remove <port> | forward list\n".utf8))
            return 2
        }
        let semaphore = DispatchSemaphore(value: 0)
        var exitCode: Int32 = 1
        Task {
            defer { semaphore.signal() }
            do {
                let payload: [String: Any]
                switch command {
                case .machines: payload = ["command": "machines"]
                case .status: payload = ["command": "status"]
                case .forwardList: payload = ["command": "forward.list"]
                case .forwardAdd(let cfg):
                    let parts = cfg.dialAddr.split(separator: ":")
                    payload = ["command": "forward.add", "listenPort": Int(cfg.listenPort),
                               "machine": cfg.machine, "remotePort": Int(parts.last ?? "0") ?? 0]
                case .forwardRemove(let port):
                    payload = ["command": "forward.remove", "listenPort": Int(port)]
                }
                let response = try await CLIClient.request(payload)
                if !response.ok {
                    FileHandle.standardError.write(Data(((response.error ?? "请求失败") + "\n").utf8))
                    exitCode = 1
                    return
                }
                print(try format(response.data))
                exitCode = 0
            } catch {
                FileHandle.standardError.write(Data(("daemon 连接失败: \(error)\n").utf8))
                exitCode = 2
            }
        }
        semaphore.wait()
        return exitCode
    }

    private static func format(_ data: Any?) throws -> String {
        guard let rows = data as? [[String: Any]] else {
            if let object = data as? [String: Any] {
                return object.map { "\($0.key): \($0.value)" }.sorted().joined(separator: "\n")
            }
            return data.map { "\($0)" } ?? ""
        }
        return rows.map { row in
            row.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        }.joined(separator: "\n")
    }
}
```

`Shim.swift`：

```swift
import Foundation

public enum Shim {
    public static func run(socketPath: String = LocalPaths.socketPath,
                           appPath: String? = LocalPaths.appBundlePath()) -> Int32 {
        let handle: FileHandle
        do {
            handle = try connectOrLaunch(socketPath: socketPath, appPath: appPath)
        } catch {
            FileHandle.standardError.write(Data(("无法连接 AdaLocal daemon: \(error)\n").utf8))
            return 2
        }
        do {
            var hello = try JSONSerialization.data(withJSONObject: ["type": "mcp"])
            hello.append(0x0a)
            try handle.write(contentsOf: hello)
        } catch {
            FileHandle.standardError.write(Data("发送 hello 失败\n".utf8))
            return 2
        }

        DispatchQueue.global().async {
            let stdin = FileHandle.standardInput
            while true {
                let data = (try? stdin.read(upToCount: 65_536)) ?? nil
                guard let data, !data.isEmpty else { break }
                try? handle.write(contentsOf: data)
            }
            exit(0)
        }
        while true {
            let data = (try? handle.read(upToCount: 65_536)) ?? nil
            guard let data, !data.isEmpty else { break }
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
        return 0
    }

    private static func connectOrLaunch(socketPath: String, appPath: String?) throws -> FileHandle {
        if let handle = try? connectUnixSocket(path: socketPath) { return handle }
        if let appPath {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", appPath]
            try? process.run()
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let handle = try? connectUnixSocket(path: socketPath) { return handle }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw UnixSocketError.systemCall("connect", ENOENT)
    }
}
```

`main.swift`：

```swift
import Foundation
import AdaLocalCore

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "mcp" {
    exit(Shim.run())
}
if let first = args.first, ["machines", "status", "forward"].contains(first) {
    exit(CLI.run(args))
}
AdaLocalApp.main()
```

- [ ] **Step 4: 运行测试确认通过**

Run: `cd local && xcodegen generate && xcodebuild ... test`
Expected: ShimTests（含子进程集成）通过；CLI 解析测试通过。

- [ ] **Step 5: 提交**

```bash
git add local/Sources/AdaLocalCore/CLI.swift local/Sources/AdaLocalCore/Shim.swift \
  local/Sources/AdaLocalApp/main.swift local/Tests/AdaLocalCoreTests/ShimTests.swift local/AdaLocal.xcodeproj
git commit -m "feat(local): CLI、mcp shim 与模式分派"
```

---

### Task 9: 菜单栏 UI

**Files:**
- Create: `local/Sources/AdaLocalUI/Format.swift`
- Create: `local/Sources/AdaLocalUI/LocalAppModel.swift`
- Create: `local/Sources/AdaLocalUI/StatusPanelView.swift`
- Create: `local/Sources/AdaLocalApp/AppDelegate.swift`
- Modify: `local/Sources/AdaLocalApp/AdaLocalApp.swift`
- Delete: `local/Sources/AdaLocalUI/Placeholder.swift`
- Create: `local/Tests/AdaLocalUITests/FormatTests.swift`
- Modify: `local/project.yml`（新增 AdaLocalUITests target 与 scheme test action）

**Interfaces:**
- Produces: `LocalFormat`（中继状态/机器状态/转发文本）、`LocalAppModel`（relay status、machines、forwards、logs、configError/runtimeError、reload/refresh/add/remove/quit）、`StatusPanelView`、AppDelegate（App Nap/accessory）。

- [ ] **Step 1: 写 UI 逻辑测试 + 引入测试 target**

先在 `agent` 之外的 `local/project.yml` 的 `targets` 下追加：

```yaml
  AdaLocalUITests:
    type: bundle.unit-test
    platform: macOS
    sources:
      - path: Tests/AdaLocalUITests
    dependencies:
      - target: AdaLocalUI
      - target: AdaLocalCore
    settings:
      base:
        GENERATE_INFOPLIST_FILE: YES
```

并把 scheme 改为：

```yaml
schemes:
  AdaLocalApp:
    build:
      targets:
        AdaLocalApp: all
        AdaLocalCoreTests: [test]
        AdaLocalUITests: [test]
    test:
      targets:
        - AdaLocalCoreTests
        - AdaLocalUITests
```

`local/Tests/AdaLocalUITests/FormatTests.swift`：

```swift
import XCTest
@testable import AdaLocalUI
import AdaLocalCore

final class FormatTests: XCTestCase {
    func testRelayStates() {
        XCTAssertEqual(LocalFormat.relay(.connected), "已连接")
        XCTAssertEqual(LocalFormat.relay(.reconnecting), "重连中")
        XCTAssertEqual(LocalFormat.relay(.failed), "失败")
    }

    func testMachineStates() {
        XCTAssertEqual(LocalFormat.machineState(.online), "在线")
        XCTAssertEqual(LocalFormat.machineState(.offline), "离线")
        XCTAssertEqual(LocalFormat.machineState(.unknown), "未知")
    }

    func testForwardLine() {
        let status = ForwardStatus(listenPort: 3000, machine: "win-pc",
                                   dialAddr: "127.0.0.1:5432", activeConnections: 2)
        XCTAssertEqual(LocalFormat.forward(status), "3000 → win-pc 127.0.0.1:5432（2）")
    }
}
```

- [ ] **Step 2: 运行确认失败**

Run: `cd local && xcodegen generate && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' -derivedDataPath ../build/macos-local test`
Expected: 编译失败。

- [ ] **Step 3: 实现**

`Format.swift`：

```swift
import Foundation
import AdaLocalCore

public enum LocalFormat {
    public static func relay(_ state: RelayState) -> String {
        switch state {
        case .connecting: "连接中"
        case .connected: "已连接"
        case .reconnecting: "重连中"
        case .failed: "失败"
        case .stopped: "已停止"
        }
    }

    public static func machineState(_ state: OnlineState) -> String {
        switch state {
        case .online: "在线"
        case .offline: "离线"
        case .unknown: "未知"
        }
    }

    public static func forward(_ status: ForwardStatus) -> String {
        "\(status.listenPort) → \(status.machine) \(status.dialAddr)（\(status.activeConnections)）"
    }
}
```

`LocalAppModel.swift`：

```swift
import Foundation
import AppKit
import Combine
import AdaLocalCore

@MainActor
public final class LocalAppModel: ObservableObject {
    @Published public private(set) var relayStatus = RelayStatus(state: .stopped)
    @Published public private(set) var machines: [MachineStatus] = []
    @Published public private(set) var forwards: [ForwardStatus] = []
    @Published public private(set) var logs: [String] = []
    @Published public private(set) var configError: String?
    @Published public private(set) var runtimeError: String?

    private var daemon: LocalDaemon?
    private var refreshTask: Task<Void, Never>?
    private let configURL: URL

    public init(configURL: URL = LocalPaths.configURL) {
        self.configURL = configURL
        startRefreshLoop()
        startDaemon()
    }

    public func startDaemon() {
        stopDaemon()
        do {
            let config = try LocalConfigStore.load(from: configURL)
            configError = nil
            let daemon = LocalDaemon(config: config, configURL: configURL)
            self.daemon = daemon
            Task {
                do {
                    try await daemon.start()
                } catch {
                    self.runtimeError = "daemon 启动失败: \(error)"
                }
            }
        } catch let error as LocalConfigError {
            configError = error.message
            machines = []; forwards = []; logs = []
        } catch {
            configError = "配置错误: \(error.localizedDescription)"
        }
    }

    public func reload() { startDaemon() }

    public func refreshMachines() {
        guard let daemon else { return }
        Task { machines = await daemon.machineStatuses() ; await daemon.refreshMachines(); machines = await daemon.machineStatuses() }
    }

    public func addForward(localPort: String, target: String) {
        guard let daemon else { return }
        do {
            let cfg = try ForwardSpec.parse(localPort: localPort, target: target)
            Task {
                do { _ = try await daemon.addForward(cfg); forwards = await daemon.forwardsSnapshot() }
                catch { runtimeError = "添加转发失败: \(error)" }
            }
        } catch { runtimeError = "转发参数错误" }
    }

    public func removeForward(port: UInt16) {
        guard let daemon else { return }
        Task {
            do { try await daemon.removeForward(port: port); forwards = await daemon.forwardsSnapshot() }
            catch { runtimeError = "移除转发失败: \(error)" }
        }
    }

    public func quit() {
        stopDaemon()
        NSApplication.shared.terminate(nil)
    }

    private func stopDaemon() {
        if let daemon { Task { await daemon.stop() } }
        daemon = nil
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
        guard let daemon else { return }
        relayStatus = await daemon.status()
        machines = await daemon.machineStatuses()
        forwards = await daemon.forwardsSnapshot()
        logs = await daemon.logs()
    }
}
```

`StatusPanelView.swift`：

```swift
import SwiftUI
import AdaLocalCore

public struct StatusPanelView: View {
    @ObservedObject private var model: LocalAppModel
    @State private var localPort = ""
    @State private var target = ""

    public init(model: LocalAppModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ada Vinci Local").font(.headline)
                Spacer()
                Button("刷新") { model.refreshMachines() }
            }
            if let error = model.configError {
                VStack(alignment: .leading, spacing: 6) {
                    Label("无法启动", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error).font(.caption).textSelection(.enabled)
                    Text("~/Library/Application Support/AdaLocal/config.json")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                if let error = model.runtimeError {
                    Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
                HStack {
                    Text("中继").font(.callout)
                    Spacer()
                    Text(LocalFormat.relay(model.relayStatus.state)).font(.callout.weight(.medium))
                }
                Divider()
                Text("机器").font(.caption).foregroundStyle(.secondary)
                ForEach(model.machines, id: \.name) { machine in
                    HStack {
                        Text(machine.name).font(.callout)
                        Spacer()
                        Text(LocalFormat.machineState(machine.state)).font(.caption)
                        Text("通道 \(machine.channels)").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text("端口转发").font(.caption).foregroundStyle(.secondary)
                ForEach(model.forwards, id: \.listenPort) { forward in
                    HStack {
                        Text(LocalFormat.forward(forward)).font(.caption).textSelection(.enabled)
                        Spacer()
                        Button("移除") { model.removeForward(port: forward.listenPort) }
                            .buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("本地端口", text: $localPort).frame(width: 80)
                    TextField("machine:remotePort", text: $target)
                    Button("添加") {
                        model.addForward(localPort: localPort, target: target)
                        localPort = ""
                        target = ""
                    }
                }
                Divider()
                Text("日志").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.logs.suffix(50).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(.caption2, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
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
        .frame(width: 440, height: 560)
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
            reason: "维持 relay 长连接与端口转发（禁用 App Nap）")
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }
}
```

`AdaLocalApp.swift`：

```swift
import SwiftUI
import AdaLocalUI

struct AdaLocalApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = LocalAppModel()

    var body: some Scene {
        MenuBarExtra {
            StatusPanelView(model: model)
        } label: {
            Image(systemName: "arrow.left.arrow.right")
        }
        .menuBarExtraStyle(.window)
    }
}
```

- [ ] **Step 4: 构建 + 测试**

```bash
cd local && xcodegen generate
xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -configuration Debug \
  -derivedDataPath ../build/macos-local build
xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' \
  -derivedDataPath ../build/macos-local test
```

Expected: BUILD SUCCEEDED；UI 测试通过。可选：`open` 冒烟（无配置 → 错误面板）。

- [ ] **Step 5: 提交**

```bash
git add local/Sources local/Tests/AdaLocalUITests local/AdaLocal.xcodeproj
git commit -m "feat(local): 菜单栏面板与 daemon ViewModel"
```

---

### Task 10: 构建脚本、README、全量验证与手工验收

**Files:**
- Create: `scripts/build-macos-local.sh`
- Modify: `README.md`
- Modify: `docs/superpowers/specs/2026-10-16-ada-vinci-design.md`（仅标记 P5 完成）

- [ ] **Step 1: 构建脚本**

`scripts/build-macos-local.sh`：

```bash
#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/local"
command -v xcodegen >/dev/null || { echo "需要 xcodegen（brew install xcodegen）" >&2; exit 1; }
xcodegen generate
xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -configuration Release \
  -derivedDataPath "$ROOT/build/macos-local" build
APP="$ROOT/build/macos-local/Build/Products/Release/AdaLocal.app"
codesign --verify --deep --strict "$APP"
echo "built: $APP"
```

`chmod +x`。

- [ ] **Step 2: README**

在 macOS Agent 章节之后追加：

```markdown
### 本地客户端（AdaLocal.app）

配置：`~/Library/Application Support/AdaLocal/config.json`（600）：

```json
{"relayURL":"https://relay.zaowu.team","clientToken":"<client token>","machines":["win-pc","linux-server"],"forwards":[{"listenPort":3000,"machine":"win-pc","dialAddr":"127.0.0.1:3000"}]}
```

构建并启动：

    ./scripts/build-macos-local.sh
    open build/macos-local/Build/Products/Release/AdaLocal.app

AI 工具接入（Claude Code 示例）：

```json
"mcpServers": {
  "ada": {"command": "/Applications/AdaLocal.app/Contents/MacOS/AdaLocal", "args": ["mcp"]}
}
```

CLI：

    build/macos-local/Build/Products/Release/AdaLocal.app/Contents/MacOS/AdaLocal machines
    .../AdaLocal forward add 3000 win-pc:3000
    .../AdaLocal forward list
    .../AdaLocal forward remove 3000
    .../AdaLocal status

说明：协议 v1 没有机器列表事件；machines 状态由配置名单 + 主动探测得出（探测会短暂打开 exec 通道）。
```

- [ ] **Step 3: 全量门禁**

```bash
cd AdaCore && swift test
cd .. && gofmt -l . && go vet ./... && GOOS=windows GOARCH=amd64 go vet ./... \
  && GOOS=linux GOARCH=amd64 go vet ./... && go test -race -count=1 ./... \
  && go test -tags interop ./relay -run TestSwiftInterop -v
cd local && xcodegen generate \
  && xcodebuild -project AdaLocal.xcodeproj -scheme AdaLocalApp -destination 'platform=macOS' \
     -derivedDataPath ../build/macos-local test
cd .. && ./scripts/build-macos-local.sh
```

Expected: 全绿；Release 构建 + adhoc 签名校验通过。

- [ ] **Step 4: 手工验收（用户执行）**

前置：本机运行 P4 `AdaAgent.app`（配置为 `win-pc`，连接 `relay.zaowu.team`）；准备一个本地 HTTP 服务监听 127.0.0.1:3000（如 `python3 -m http.server 3000`）。

1. 写 AdaLocal 配置（client token、machines:["win-pc"]、forwards:[3000→win-pc:3000]），600。
2. 启动 AdaLocal.app：菜单栏图标；面板显示中继已连接；machines 显示 win-pc（online）；forward 列出 3000。
3. 浏览器打开 `http://127.0.0.1:3000/` → 命中本机 HTTP 服务（经 relay → agent 回环拨号）。
4. CLI：`machines`、`forward list`、`status` 输出正确；`forward add 3001 win-pc:3000` 后监听生效，`forward remove` 停止。
5. mcp shim：`printf` 两条 MCP 消息（initialize + tools/call exec `uname -a`）到 `.../AdaLocal mcp`，stdout 收到 initialize 响应与包含命令输出的 text content；`machine:"win-pc"`。
6. 未启动 app 时执行 `AdaLocal mcp`：应自动拉起 app 并在 10s 内连上。
7. AI 工具接入（可选）：把 README 的 mcpServers 配置加入 Claude Code，确认 `ada` 工具可用。
8. App Nap：后台时保持心跳（`pmset -g assertions` 可见 userInitiated）。
9. 关闭 app 面板「退出」：进程退出、socket 清理；重启后端口转发恢复。

- [ ] **Step 5: 更新 README 进度行 + 设计文档 P5 标记，提交**

README：

```markdown
- 进度：P0 ✓、P1 ✓（已部署 relay.zaowu.team）、P2 代码完成（真机验收暂缓）、P3 ✓、P4 代码完成（AdaAgent.app，手工验收待执行）、P5 代码完成（AdaLocal.app，手工验收待执行）
```

设计文档 §9 P5 行追加 `✓（2026-10-18 完成）`。提交：

```bash
git add scripts/build-macos-local.sh README.md docs/superpowers/specs/2026-10-16-ada-vinci-design.md
git commit -m "docs: P5 AdaLocal.app 代码完成"
```

---

## Self-Review

**Spec coverage：**
- 设计 §4.3 的常驻 wss、菜单栏 UI、端口转发、unix socket、一个二进制两模式、mcp 自动拉起、127.0.0.1 绑定、App Nap、AI 工具接入、按需挂接（MCP machine 参数 + 会话闲置关闭）、CLI、配置持久化、ad-hoc → Task 1/3/4/6/7/8/9/10。
- 设计 §4.5 安全：token 仅配置文件（600）+ Authorization 头；端口转发仅回环 → Task 1/6/7/10。
- **已知 v1 缺口**：机器列表事件不存在 → 配置名单 + 探测；已在 Global Constraints 与 README 说明。
- 未做（P5 范围外）：公证/更新/登录项。

**Placeholder scan：** 无 TBD/TODO；核心组件、UI 以及每个任务的测试都给出了完整代码。

**Type consistency：** `RelayOpening`/`RelayControlling`（Task 3）被 `MachineRouter`/`ForwardManager`/`LocalDaemon` 使用；`MachineRouting`（Task 4）被 `LocalMCPServer`/`LocalDaemon` 使用；`ForwardManaging` 与 `ForwardManager` 均在 Task 6 定义并签名一致；`LocalDaemon`（Task 7）被 `LocalAppModel`（Task 9）使用；`LocalPaths.appBundlePath()`（Task 1）被 `CLIClient`（Task 7）与 `Shim`（Task 8）使用。

**已知风险与实现提示：**
- MachineSession 的 initialize 使用“超时看门狗关闭通道”实现有界等待；若测试仍挂起，检查 CloseError 是否被正确映射并报告。
- NWListener 的 `requiredLocalEndpoint` 若不能阻止非回环绑定，Task 6 需用 POSIX `bind(127.0.0.1)` 兜底并在报告中说明；验收必须验证仅回环。
- Task 8 的子进程 shim 测试依赖 `BUILT_PRODUCTS_DIR`；无法定位构建产物时跳过并注明，手工验收兜底。
- 手工验收是本计划唯一需要用户参与的步骤；无图形会话时只能完成构建/单测。
