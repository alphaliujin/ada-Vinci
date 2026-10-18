import XCTest
import Network
import Darwin
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

final class ForwardTests: XCTestCase {
    // MARK: - echo 往返 + 通道 EOF 传播为 TCP FIN

    func testEchoRoundtripAndHalfClose() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "listener ready")
        let sawFIN = expectation(description: "echo server saw FIN")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            func recv() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
                    if let data, !data.isEmpty {
                        conn.send(content: data, completion: .contentProcessed { _ in recv() })
                    } else if isComplete {
                        sawFIN.fulfill()
                        conn.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                  completion: .contentProcessed { _ in conn.cancel() })
                    }
                }
            }
            recv()
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port).rawValue

        let dialAddr = "127.0.0.1:\(port)"
        let (client, agent) = await makePair(dialAddr: dialAddr)
        let guardTask = watchdog(client: client, agent: agent, seconds: 10)
        defer { guardTask.cancel() }

        let open = try OpenPayload(type: .tcpForward, target: "local", dialAddr: dialAddr).json()
        let ch = try await client.openChannel(open)
        try await ch.write(Data("ping".utf8))
        var got = Data()
        while got.count < 4, let chunk = try await ch.read() { got.append(chunk) }
        XCTAssertEqual(got, Data("ping".utf8))

        // 通道本端 CLOSE(normal) → Forward 读到 EOF → 向 TCP 发 FIN（半关闭），
        // 服务器应观察到 isComplete，随后正常收尾。
        await ch.close()
        while let _ = try await ch.read() {} // 排空至 EOF
        await fulfillment(of: [sawFIN], timeout: 5)

        await client.close()
        await agent.close()
    }

    // MARK: - 拨号失败 → CLOSE(REJECTED)

    func testDialFailureClosesChannelRejected() async throws {
        // 刚释放的本地临时端口：connect 被内核立即拒绝（RST）。
        let port = try refusedLocalPort()
        let dialAddr = "127.0.0.1:\(port)"
        let (client, agent) = await makePair(dialAddr: dialAddr)
        let guardTask = watchdog(client: client, agent: agent, seconds: 10)
        defer { guardTask.cancel() }

        let open = try OpenPayload(type: .tcpForward, target: "local", dialAddr: dialAddr).json()
        let ch = try await client.openChannel(open)
        do {
            while let _ = try await ch.read() {}
            XCTFail("拨号失败应以 CloseError(.rejected) 结束通道")
        } catch let error as CloseError {
            XCTAssertEqual(error.reason, .rejected)
        }

        await client.close()
        await agent.close()
    }

    // MARK: - 工具

    private func makePair(dialAddr: String) async -> (Session, Session) {
        let (clientTr, agentTr) = await PipeTransport.pair()
        let client = Session(transport: clientTr, role: .initiator, handler: nil)
        let agent = Session(transport: agentTr, role: .acceptor) { ch, _ in
            Task { _ = await Forward.run(channel: ch, dialAddr: dialAddr) }
        }
        return (client, agent)
    }

    /// 兜底看门狗：任何环节卡死时关闭会话，让阻塞的 read 抛错而不是挂死测试。
    private func watchdog(client: Session, agent: Session, seconds: Double) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await client.close()
            await agent.close()
        }
    }

    /// 绑定到本地临时端口后立即释放：对象返回时该端口无人监听，
    /// connect 会被内核立即拒绝（RST），不必等待拨号超时。
    private func refusedLocalPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(errnoCode()) }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw POSIXError(errnoCode()) }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else { throw POSIXError(errnoCode()) }
        return UInt16(bigEndian: local.sin_port)
    }
}

private func errnoCode() -> POSIXErrorCode {
    POSIXErrorCode(rawValue: errno) ?? .EIO
}
