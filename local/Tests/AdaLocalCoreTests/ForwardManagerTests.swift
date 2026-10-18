import XCTest
import Foundation
import Darwin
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
        defer { if fd >= 0 { close(fd) } }
        for _ in 0..<100 {
            fd = (try? connectTCP(host: "127.0.0.1", port: port)) ?? -1
            if fd >= 0 { break }
            usleep(20_000)
        }
        XCTAssertGreaterThanOrEqual(fd, 0, "本地监听未就绪")

        try writeAll(fd, Data("ping".utf8))
        XCTAssertEqual(try readExactly(fd, 4), Data("ping".utf8))
        let connectedActive = await waitForActive(manager, port: port, expected: 1)
        XCTAssertTrue(connectedActive, "客户端连接期间 activeConnections 应为 1")

        close(fd)
        fd = -1

        let closedActive = await waitForActive(manager, port: port, expected: 0)
        XCTAssertTrue(closedActive, "客户端关闭后 activeConnections 应回到 0")

        await manager.stop()
        let remaining = await manager.list()
        XCTAssertTrue(remaining.isEmpty)
    }

    /// 重复登记同一端口必须失败，且不能影响已生效的条目。
    func testDuplicatePortAddFailsAndKeepsExistingEntry() async throws {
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

        do {
            try await manager.add(ForwardConfig(listenPort: port, machine: "other", dialAddr: "127.0.0.1:2"))
            XCTFail("重复端口应失败")
        } catch {
            XCTAssertEqual(error as? ForwardManagerError, .portInUse(port))
        }

        let statuses = await manager.list()
        XCTAssertEqual(statuses.count, 1, "重复 add 不应新增或删除条目")
        XCTAssertEqual(statuses.first?.machine, "m", "原条目保持不变")
        XCTAssertEqual(statuses.first?.listenPort, port)

        // 原监听仍然工作（可建立连接，且活动计数正常）。
        var probe = (try? connectTCP(host: "127.0.0.1", port: port)) ?? -1
        XCTAssertGreaterThanOrEqual(probe, 0, "原监听应仍可连接")
        let accepted = await waitForActive(manager, port: port, expected: 1)
        XCTAssertTrue(accepted, "连接应被接受")
        if probe >= 0 { close(probe); probe = -1 }
        let drained = await waitForActive(manager, port: port, expected: 0)
        XCTAssertTrue(drained, "连接关闭后 activeConnections 应回到 0")

        await manager.stop()
        let remaining = await manager.list()
        XCTAssertTrue(remaining.isEmpty)
    }

    /// 轮询等待某端口的活动连接数达到期望值（连接建立/拆除是异步的）。
    private func waitForActive(_ manager: ForwardManager, port: UInt16, expected: Int,
                               timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let statuses = await manager.list()
            if let status = statuses.first(where: { $0.listenPort == port }),
               status.activeConnections == expected {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// 端口已被占用时 add 必须快速失败且不留下"在听"的登记。
    func testPortInUseFailsAndDoesNotRegister() async throws {
        let occupied = try freeTCPPort()
        let fd = try listenLoopback(occupied)
        defer { close(fd) }
        let (clientTr, _) = await PipeTransport.pair()
        let manager = ForwardManager(opener: FakeOpening(transport: clientTr))
        do {
            try await manager.add(ForwardConfig(listenPort: occupied, machine: "m", dialAddr: "127.0.0.1:1"))
            XCTFail("端口被占用时应失败")
        } catch {
            XCTAssertEqual(error as? ForwardManagerError, .portInUse(occupied))
        }
        let entries = await manager.list()
        XCTAssertTrue(entries.isEmpty)
        await manager.stop()
    }

    /// 安全约束：监听只绑回环，绝不能暴露到其他接口。
    func testListenerBindsLoopbackOnly() async throws {
        let lsof = ["/usr/sbin/lsof", "/usr/bin/lsof"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        guard let lsof else { throw XCTSkip("lsof 不可用") }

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

        // 等监听就绪（lsof 只有在 bind+listen 后才可见）。
        var probe: Int32 = -1
        for _ in 0..<100 {
            probe = (try? connectTCP(host: "127.0.0.1", port: port)) ?? -1
            if probe >= 0 { break }
            usleep(20_000)
        }
        XCTAssertGreaterThanOrEqual(probe, 0, "本地监听未就绪")
        if probe >= 0 { close(probe) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: lsof)
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

        XCTAssertTrue(output.contains("127.0.0.1:\(port)"), "未发现回环监听: \(output)")
        XCTAssertFalse(output.contains("*:\(port)"), "监听绑定到所有接口: \(output)")
        XCTAssertFalse(output.contains("0.0.0.0:\(port)"), "监听绑定到通配地址: \(output)")
        XCTAssertFalse(output.contains("[::]:\(port)"), "监听绑定到 IPv6 通配地址: \(output)")
        await manager.stop()
    }
}

/// 在 127.0.0.1:<port> 上起一个仅供测试占用的 POSIX 监听。
private func listenLoopback(_ port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw UnixSocketError.systemCall("socket", errno) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = port.bigEndian
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else { let e = errno; close(fd); throw UnixSocketError.systemCall("bind", e) }
    guard listen(fd, 1) == 0 else { let e = errno; close(fd); throw UnixSocketError.systemCall("listen", e) }
    return fd
}
