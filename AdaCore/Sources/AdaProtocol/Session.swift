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
    /// 无等待者时可缓存的事件上限；正常 client 只有一个消费循环，恶意
    /// relay 无法用无限 EVENT 撑大内存。
    private static let maxPendingEvents = 1024

    // 每个等待调用持有独立 token：超时或 PONG 只能恢复属于本次调用的等待者，
    // 不会跨调用恢复或丢失 continuation。预期用法仍是单个事件消费循环，
    // 但并发重叠调用也是安全的。timer 在事件/PONG 送达或会话关闭时取消，
    // 否则会睡满超时并强持有 Session（长超时下延迟释放）。
    private var eventWaiters: [(id: UUID, continuation: CheckedContinuation<SessionEventResult, Never>, timer: Task<Void, Never>?)] = []
    private var pingWaiters: [PingWaiter] = []
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    private struct PingWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
        var timer: Task<Void, Never>?
    }

    public init(transport: Transport, role: Role, handler: Handler?) {
        self.transport = transport
        self.role = role
        self.handler = handler
        self.sender = SerialSender(transport)
        Task { [weak self] in await self?.readLoop() }
    }

    public func openChannel(_ payload: Data) async throws -> Channel {
        // 必须在分配 ID / 注册通道前拒绝：finish 清表后会 await kill，
        // 期间的重入不得再向表中加入 finish 快照之外的通道。
        guard !closed else { throw SessionError.closed }
        guard role == .initiator else { throw SessionError.notInitiator }
        guard nextID < UInt32.max / 2 - 1 else { throw SessionError.idExhausted }
        nextID += 1
        let id = nextID
        let ch = Channel(id: id, session: self)
        channels[id] = ch
        do {
            try await sendFrame(Frame(kind: .open, channel: id, payload: payload))
        } catch {
            channels.removeValue(forKey: id)
            throw error
        }
        return ch
    }

    public func sendEvent(_ payload: Data) async throws {
        try await sendFrame(Frame(kind: .event, payload: payload))
    }

    public func nextEvent(timeout: Duration) async -> SessionEventResult {
        if !pendingEvents.isEmpty { return .event(pendingEvents.removeFirst()) }
        if closed { return .closed }
        let token = UUID()
        return await withCheckedContinuation { (cont: CheckedContinuation<SessionEventResult, Never>) in
            let timer = Task { try? await Task.sleep(for: timeout); self.eventTimeout(token) }
            eventWaiters.append((id: token, continuation: cont, timer: timer))
        }
    }

    public func ping(timeout: Duration) async throws {
        if closed { throw failure ?? SessionError.closed }
        let token = UUID()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let timer = Task { try? await Task.sleep(for: timeout); self.pingTimeout(token) }
            pingWaiters.append(PingWaiter(id: token, continuation: cont, timer: timer))
            Task {
                do {
                    let payload = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
                    try await self.sender.send(Frame(kind: .ping, payload: payload).encode())
                } catch { self.failPing(token, error) }
            }
        }
    }

    public func waitClosed() async {
        if closed { return }
        await withCheckedContinuation { closeWaiters.append($0) }
    }

    public func close() async { await finish(error: nil) }

    func sendFrame(_ frame: Frame) async throws {
        guard frame.payload.count <= maxPayload else { throw ProtocolError.tooLarge }
        try await sender.send(frame.encode())
    }

    func removeChannelIfBothClosed(_ id: UInt32) {
        channels.removeValue(forKey: id)
    }

    /// 仅当 ID 仍映射到预期通道实例时移除，防止晚到的错误路径误删复用同 ID 的新通道。
    func removeChannelIfBothClosed(_ id: UInt32, ifIdenticalTo ch: Channel) {
        if channels[id] === ch {
            channels.removeValue(forKey: id)
        }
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
                        // 拒绝后必须排空对端在途 DATA 并归还信用，否则
                        // relay 泵会在窗口耗尽后永久阻塞。
                        await ch.closeAndDrain(reason: .rejected)
                        _ = await ch.closeRecv(reason: .rejected)
                        self.removeChannelIfBothClosed(frame.channel, ifIdenticalTo: ch)
                    }
                }
            } else {
                // 无 handler 同样走有界排空；在独立 Task 中做，避免阻塞读循环。
                await ch.close(reason: .rejected)
                Task {
                    await ch.drain()
                    _ = await ch.closeRecv(reason: .rejected)
                    self.removeChannelIfBothClosed(frame.channel, ifIdenticalTo: ch)
                }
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
            // §4：任意 channel-0 PONG 都是存活信号（Go proto.Session 同样只看通道），
            // 不校验 payload 是否回显本端 PING nonce；恢复全部在途等待者。
            guard frame.channel == 0 else { return }
            for waiter in pingWaiters {
                waiter.timer?.cancel()
                waiter.continuation.resume()
            }
            pingWaiters.removeAll()
        case .event:
            guard frame.channel == 0 else {
                throw ProtocolError.violation("EVENT 非控制通道")
            }
            if !eventWaiters.isEmpty {
                let waiter = eventWaiters.removeFirst()
                waiter.timer?.cancel()
                waiter.continuation.resume(returning: .event(frame.payload))
            } else {
                guard pendingEvents.count < Self.maxPendingEvents else {
                    throw ProtocolError.violation("未消费的 EVENT 超过上限")
                }
                pendingEvents.append(frame.payload)
            }
        }
    }

    private func eventTimeout(_ token: UUID) {
        guard let index = eventWaiters.firstIndex(where: { $0.id == token }) else { return }
        let waiter = eventWaiters.remove(at: index)
        waiter.continuation.resume(returning: .timeout)
    }

    private func pingTimeout(_ token: UUID) {
        resumePing(token, with: SessionError.pingTimeout)
    }

    private func failPing(_ token: UUID, _ error: Error) {
        resumePing(token, with: error)
    }

    private func resumePing(_ token: UUID, with error: Error) {
        guard let index = pingWaiters.firstIndex(where: { $0.id == token }) else { return }
        let waiter = pingWaiters.remove(at: index)
        // 计时任务自身触发（pingTimeout）时 cancel 是空操作；PONG / 发送失败 /
        // 会话关闭路径取消可避免任务睡满超时并强持有 Session。
        waiter.timer?.cancel()
        waiter.continuation.resume(throwing: error)
    }

    private func finish(error: Error?) async {
        guard !closed else { return }
        closed = true
        failure = error
        // 先清空 channels 表再 kill：Channel 强引用 Session，清表后不形成引用循环。
        let all = Array(channels.values)
        channels.removeAll()
        for ch in all { await ch.kill() }
        let eventWaiters = self.eventWaiters
        self.eventWaiters.removeAll()
        for waiter in eventWaiters {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: .closed)
        }
        let pingWaiters = self.pingWaiters
        self.pingWaiters.removeAll()
        for waiter in pingWaiters {
            waiter.timer?.cancel()
            waiter.continuation.resume(throwing: error ?? SessionError.closed)
        }
        let closeWaiters = self.closeWaiters
        self.closeWaiters.removeAll()
        for waiter in closeWaiters { waiter.resume() }
        await transport.close()
    }
}
