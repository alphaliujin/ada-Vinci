import XCTest
@testable import AdaProtocol
import TestSupport

final class FlowControlTests: XCTestCase {
    func testWriterBlocksAtInitialWindowUntilWindowReturned() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let reader = Session(transport: tb, role: .acceptor) { ch, _ in
            try? await Task.sleep(for: .milliseconds(100))
            var total = 0
            // try? 会扁平化 read() 的 Data??：条件绑定已解包，EOF（nil）直接结束循环。
            while total < initialWindow + 1024, let chunk = try? await ch.read() {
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

    func testCancelledReadReturnsWithoutPeerClose() async throws {
        // CLOSE 只关闭发送方向，不会唤醒本地 readWaiters；任务取消必须
        // 自己能摘除等待者，否则 initialize 超时后的 reader.cancel() 会
        // 让 continuation 永久悬挂。
        let (ta, tb) = await PipeTransport.pair()
        let peer = Session(transport: tb, role: .acceptor) { _, _ in }
        let reader = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await reader.openChannel(Data())

        let cancelled = expectation(description: "read cancelled")
        let task = Task {
            do {
                _ = try await ch.read()
                XCTFail("取消后的读不应成功返回")
            } catch is CancellationError {
                cancelled.fulfill()
            } catch {
                XCTFail("错误类型不符: \(error)")
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await fulfillment(of: [cancelled], timeout: 2)

        await reader.close()
        await peer.close()
    }

    /// CLOSE 是半关闭：关闭方必须继续读并归还 WINDOW，否则对端写着写着
    /// 就会在窗口耗尽后永久阻塞（relay 泵正是这个位置）。
    func testCloseAndDrainReturnsCreditToPeer() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let writerDone = expectation(description: "peer write completed")
        let peer = Session(transport: tb, role: .acceptor) { ch, _ in
            Task {
                try? await ch.write(Data(repeating: 0x5A, count: initialWindow + 64 * 1024))
                await ch.close()
                writerDone.fulfill()
            }
        }
        let closer = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await closer.openChannel(Data())
        try await Task.sleep(for: .milliseconds(50))

        await ch.closeAndDrain(grace: .seconds(2))
        await fulfillment(of: [writerDone], timeout: 3)

        await closer.close()
        await peer.close()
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

    func testConcurrentWritesAreSerialized() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let received = expectation(description: "received")
        let box = LockedBox<Data>()
        let acceptor = Session(transport: tb, role: .acceptor) { ch, _ in
            Task {
                var data = Data()
                while let chunk = try? await ch.read() { data.append(chunk) }
                box.set(data)
                received.fulfill()
            }
        }
        let initiator = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await initiator.openChannel(Data())
        // 总量小于初始窗口，确保两个写调用都能完成，只需验证不交错。
        let a = Data(repeating: 0xAA, count: maxPayload * 2 + 100)
        let b = Data(repeating: 0xBB, count: maxPayload * 2 + 100)
        async let writeA: Void = ch.write(a)
        async let writeB: Void = ch.write(b)
        _ = try await (writeA, writeB)
        await ch.close()
        await fulfillment(of: [received], timeout: 3)
        let got = box.get() ?? Data()
        XCTAssertEqual(got.count, a.count + b.count)
        XCTAssertTrue(got == a + b || got == b + a, "并发写调用发生字节交错")
        await initiator.close(); await acceptor.close()
    }

    // MARK: - Task 3 评审遗留问题 4：Session 等待者不得跨调用恢复

    func testOverlappingEventTimeoutsResumeIndependently() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let session = Session(transport: ta, role: .initiator, handler: nil)
        _ = tb

        let shortDone = expectation(description: "short timeout")
        let longDone = expectation(description: "long timeout")
        let short = LockedBox<(SessionEventResult, Duration)>()
        let long = LockedBox<(SessionEventResult, Duration)>()

        Task {
            let start = ContinuousClock.now
            let result = await session.nextEvent(timeout: .milliseconds(100))
            short.set((result, ContinuousClock.now - start))
            shortDone.fulfill()
        }
        Task {
            // 让第二个调用在第一个之后注册，旧实现会因此覆盖第一个等待者。
            try? await Task.sleep(for: .milliseconds(50))
            let start = ContinuousClock.now
            let result = await session.nextEvent(timeout: .milliseconds(400))
            long.set((result, ContinuousClock.now - start))
            longDone.fulfill()
        }

        await fulfillment(of: [shortDone, longDone], timeout: 3)

        guard let (shortResult, shortElapsed) = short.get(),
              let (longResult, longElapsed) = long.get() else {
            return XCTFail("重叠的 nextEvent 未被全部唤醒")
        }
        guard case .timeout = shortResult else {
            return XCTFail("短超时应返回 .timeout，实际 \(shortResult)")
        }
        guard case .timeout = longResult else {
            return XCTFail("长超时应返回 .timeout，实际 \(longResult)")
        }
        XCTAssertLessThan(shortElapsed, .milliseconds(350), "短超时被其它等待者延迟")
        XCTAssertGreaterThanOrEqual(longElapsed, .milliseconds(300), "长超时被提前恢复")
        await session.close()
    }

    // MARK: - Task 3 评审遗留问题 5：Session 释放后 Channel 调用不得 trap

    func testChannelCallsDoNotTrapAfterSessionReleased() async throws {
        let (ta, tb) = await PipeTransport.pair()
        var session: Session? = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await session!.openChannel(Data())
        let weakSession = WeakRef(session)
        await session!.close()
        session = nil

        // 旧实现为 unowned：readLoop 退出后 Session 可被释放，再调用 Channel 会 trap。
        // 新实现 Channel 强持有 Session，因此不必（也不会）等到 nil。
        for _ in 0..<50 where weakSession.value != nil {
            try? await Task.sleep(for: .milliseconds(10))
        }

        await ch.close()
        do {
            while let _ = try await ch.read() {
                XCTFail("会话已关闭，不应再读到数据")
            }
            XCTFail("应抛出 sessionClosed")
        } catch ChannelError.sessionClosed {
            // 预期路径。
        }
        _ = tb
    }

    // MARK: - Review fix round 1：关闭后的生命周期安全

    /// 事件送达后计时任务必须被取消：否则任务睡满超时并强持有 Session，
    /// 长超时（agent 用 86400s）下会话延迟释放。这里用 5s 超时 + 事件即达，
    /// 断言弱引用在远短于超时的时间内（2s 界）变为 nil。
    func testEventDeliveryCancelsTimerAndReleasesSession() async throws {
        let (ta, tb) = await PipeTransport.pair()
        var session: Session? = Session(transport: ta, role: .initiator, handler: nil)
        let weakSession = WeakRef(session)
        let gotEvent = expectation(description: "event delivered")

        Task {
            switch await session!.nextEvent(timeout: .seconds(5)) {
            case .event(let data):
                XCTAssertEqual(data, Data("ev".utf8))
            default:
                XCTFail("应收到事件而非超时/关闭")
            }
            gotEvent.fulfill()
        }
        // 让等待者先注册，再投递事件。
        try? await Task.sleep(for: .milliseconds(50))
        try await tb.send(Frame(kind: .event, channel: 0, payload: Data("ev".utf8)).encode())
        await fulfillment(of: [gotEvent], timeout: 2)

        await session!.close()
        session = nil

        let start = ContinuousClock.now
        while weakSession.value != nil, ContinuousClock.now - start < .seconds(2) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(weakSession.value, "计时任务未被取消，Session 未在超时前释放")
        _ = tb
    }

    func testOpenChannelAfterCloseThrowsSessionClosed() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let session = Session(transport: ta, role: .initiator, handler: nil)
        await session.close()

        do {
            _ = try await session.openChannel(Data())
            XCTFail("关闭后 openChannel 应抛 SessionError.closed")
        } catch let e as SessionError {
            XCTAssertEqual(e, .closed)
        }
        _ = tb
    }

    func testConcurrentWaitClosedCallersAllResume() async throws {
        let (ta, tb) = await PipeTransport.pair()
        let session = Session(transport: ta, role: .initiator, handler: nil)
        let first = expectation(description: "first waitClosed")
        let second = expectation(description: "second waitClosed")

        Task {
            await session.waitClosed()
            first.fulfill()
        }
        Task {
            await session.waitClosed()
            second.fulfill()
        }
        // 给两个 waitClosed 调用注册的机会，再关闭会话。
        try? await Task.sleep(for: .milliseconds(50))
        await session.close()

        await fulfillment(of: [first, second], timeout: 2)
        _ = tb
    }
}

private final class WeakRef<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T?) { self.value = value }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
