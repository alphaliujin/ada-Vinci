import XCTest
@testable import AdaLocalCore

/// 把 accept 队列上创建的 UnixConnection 安全转交给测试线程。
private final class ServerConnBox: @unchecked Sendable {
    private let lock = NSLock()
    private var conn: UnixConnection?

    func set(_ conn: UnixConnection) {
        lock.lock(); self.conn = conn; lock.unlock()
    }

    func get() -> UnixConnection? {
        lock.lock(); defer { lock.unlock() }
        return conn
    }
}

/// 跨线程累计已写字节数。
private final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0

    func add(_ n: Int) {
        lock.lock(); bytes += n; lock.unlock()
    }

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return bytes
    }
}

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
        let a = try await client.readLine()
        let b = try await client.readLine()
        let c = try await client.readLine()
        XCTAssertEqual(a, Data("a".utf8))
        XCTAssertEqual(b, Data("b".utf8))
        XCTAssertEqual(c, Data("c".utf8))
        await client.close()
    }

    func testPartialChunksReassembled() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        try listener.start { handle in
            Task {
                let conn = UnixConnection(handle: handle)
                try? await conn.write(Data("hel".utf8))
                try? await Task.sleep(for: .milliseconds(50))
                try? await conn.write(Data("lo\n".utf8))
                await conn.close()
            }
        }
        let client = UnixConnection(handle: try connectUnixSocket(path: path))
        let line = try await client.readLine()
        XCTAssertEqual(line, Data("hello".utf8))
        await client.close()
    }

    func testStopUnlinksSocketPath() throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        try listener.start { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        listener.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    /// 第二个实例必须被拒绝，且它的 stop() 不得删除第一个实例的 socket。
    func testSecondInstanceIsRejectedWithoutStealingSocket() throws {
        let path = tempSocketPath()
        let first = UnixListener(path: path)
        defer { first.stop() }
        try first.start { _ in }

        let second = UnixListener(path: path)
        do {
            try second.start { _ in }
            XCTFail("第二个实例不应启动成功")
        } catch let error as UnixSocketError {
            guard case .alreadyRunning = error else {
                return XCTFail("错误类型不符: \(error)")
            }
        }
        second.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "不得删除运行中实例的 socket")
        // 第一个实例仍然可用。
        let client = try connectUnixSocket(path: path)
        try? client.close()
    }

    /// 两端 socket 都必须置 SO_NOSIGPIPE：对端断开后写入只能返回 EPIPE，
    /// 不能以 SIGPIPE 杀死宿主进程。
    func testSocketsDisableSigPipe() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        let checked = expectation(description: "accepted socket inspected")
        try listener.start { handle in
            var value: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(handle.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &value, &size)
            XCTAssertEqual(value, 1, "accept 端未设置 SO_NOSIGPIPE")
            checked.fulfill()
            try? handle.close()
        }
        let client = try connectUnixSocket(path: path)
        var value: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(client.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &value, &size)
        XCTAssertEqual(value, 1, "connect 端未设置 SO_NOSIGPIPE")
        await fulfillment(of: [checked], timeout: 2)
        try? client.close()
    }

    /// 终止路径（⌘Q/AppleScript）不等 async stop：同步清理必须只删本实例
    /// 拥有的路径。
    func testCleanupOwnedPathUnlinksSocket() throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        try listener.start { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        UnixListener.cleanupOwnedPath(path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        listener.stop()
    }

    /// accept 的瞬态错误（EINTR/ECONNABORTED/fd 耗尽）必须继续循环，
    /// 只有 stop() 路径的错误（EBADF/EINVAL）和未知错误才退出。
    func testAcceptErrorDisposition() {
        XCTAssertEqual(acceptErrorDisposition(EINTR), .continueImmediately)
        XCTAssertEqual(acceptErrorDisposition(ECONNABORTED), .continueImmediately)
        XCTAssertEqual(acceptErrorDisposition(EMFILE), .retryLater)
        XCTAssertEqual(acceptErrorDisposition(ENFILE), .retryLater)
        XCTAssertEqual(acceptErrorDisposition(EBADF), .stop)
        XCTAssertEqual(acceptErrorDisposition(EINVAL), .stop)
        XCTAssertEqual(acceptErrorDisposition(ENOTSOCK), .stop, "未知错误不应重试")
    }

    /// close() 必须唤醒挂起中的 readLine：调用方及时收到 nil（EOF），
    /// 而不是永久等待。若实现有误，这里会挂起——这正是要防的回归。
    func testCloseResumesPendingReadWithEOF() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        let serverBox = ServerConnBox()
        try listener.start { handle in
            // 持有连接但不写任何数据，readLine 必然挂起在等待者上。
            serverBox.set(UnixConnection(handle: handle))
        }
        let client = UnixConnection(handle: try connectUnixSocket(path: path))
        let readTask = Task { try await client.readLine() }
        // 给 readLine 注册等待者的机会（对端无数据，挂起是唯一可能）。
        try await Task.sleep(for: .milliseconds(200))
        await client.close()
        let line = try await readTask.value
        XCTAssertNil(line, "close 后挂起的 readLine 应以 nil（EOF）返回")
        if let server = serverBox.get() {
            await server.close()
        }
    }

    /// readLine 挂起在等待者上时任务取消必须即时抛出 CancellationError：
    /// 等待者被摘除（close 的全量唤醒不会重复恢复同一 continuation，无
    /// crash/挂起），且未关闭的连接上重新 readLine 仍应正常工作。
    func testReadLineCancellationUnregistersWaiter() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        let serverBox = ServerConnBox()
        try listener.start { handle in
            // 持有连接但不写任何数据，客户端 readLine 必然挂起在等待者上。
            serverBox.set(UnixConnection(handle: handle))
        }
        let client = UnixConnection(handle: try connectUnixSocket(path: path))

        // 1. 挂起中的 readLine 被取消：抛 CancellationError 而非永久挂起。
        let first = Task { try await client.readLine() }
        try await Task.sleep(for: .milliseconds(200))
        first.cancel()
        do {
            _ = try await first.value
            XCTFail("任务取消后挂起的 readLine 应抛 CancellationError")
        } catch is CancellationError {
            // 预期：取消即时唤醒等待者。
        }

        // 2. 连接未关闭：重新 readLine 仍可正常读到数据。
        let server = try XCTUnwrap(serverBox.get(), "accept 未交付服务端连接")
        try await server.write(Data("still-alive\n".utf8))
        let second = try await client.readLine()
        XCTAssertEqual(second, Data("still-alive".utf8))

        // 3. 再次取消挂起的 readLine 后 close()：等待者已摘除，close 的
        //    全量唤醒不会双重恢复同一 continuation。
        let third = Task { try await client.readLine() }
        try await Task.sleep(for: .milliseconds(200))
        third.cancel()
        try await Task.sleep(for: .milliseconds(100))  // 让取消恢复先落地
        await client.close()
        do {
            _ = try await third.value
            XCTFail("任务取消后挂起的 readLine 应抛 CancellationError")
        } catch is CancellationError {
            // 预期：close() 未导致双重恢复或挂起。
        }
        await server.close()
    }

    /// 消费端不调用 readLine 时不得持续读入：DispatchSourceRead 挂起、
    /// 内核缓冲积满后客户端 write 必须停滞（真背压）。有界观察断言：
    /// 观测窗口内客户端写不满 2 MiB，写入字节数被内核缓冲容量卡住。
    /// 若无背压（旧实现恒读），2 MiB 本地写入毫秒级完成，窗口内必然写满。
    func testBackpressureStopsReadingWhenConsumerSlow() async throws {
        let path = tempSocketPath()
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        let serverBox = ServerConnBox()
        try listener.start { handle in
            // 收紧接收缓冲，让停滞发生在最初几十 KiB 内，测试更快更确定。
            var small: Int32 = 4 * 1024
            setsockopt(handle.fileDescriptor, SOL_SOCKET, SO_RCVBUF, &small,
                       socklen_t(MemoryLayout<Int32>.size))
            // 只持有连接，永不调用 readLine。
            serverBox.set(UnixConnection(handle: handle))
        }

        let rawHandle = try connectUnixSocket(path: path)
        var small: Int32 = 4 * 1024
        setsockopt(rawHandle.fileDescriptor, SOL_SOCKET, SO_SNDBUF, &small,
                   socklen_t(MemoryLayout<Int32>.size))
        let client = UnixConnection(handle: rawHandle)
        defer { Task { await client.close() } }

        let line = Data(repeating: 0x41, count: 1023) + Data([0x0a])  // 1 KiB/行
        let total = 2 * 1024 * 1024
        let counter = ByteCounter()
        let writeTask = Task {
            var sent = 0
            while sent < total {
                do {
                    try await client.write(line)
                    sent += line.count
                    counter.add(line.count)
                } catch {
                    break  // 对端关闭（解堵时 EPIPE）
                }
            }
        }
        // 有界观测窗口：背压生效时写停滞；窗口远大于本地 2 MiB 写满所需的
        // 毫秒级时间，窗口内写满即说明没有背压。
        try await Task.sleep(for: .seconds(3))
        let sentBytes = counter.value
        XCTAssertLessThan(sentBytes, total,
                          "消费端不读时客户端写入应在缓冲满后停滞（已写 \(sentBytes)/\(total)）")
        // 解堵：关闭服务端连接，让阻塞中的 write 以 EPIPE 结束。
        if let server = serverBox.get() {
            await server.close()
        }
        writeTask.cancel()
    }
}
