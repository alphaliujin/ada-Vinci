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
        close(fd)
        fd = -1

        await manager.stop()
        let remaining = await manager.list()
        XCTAssertTrue(remaining.isEmpty)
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
