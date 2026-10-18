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
        return await withCheckedContinuation { (cont: CheckedContinuation<SessionEventResult, Never>) in
            eventWaiter = cont
            Task { try? await Task.sleep(for: timeout); self.eventTimeout() }
        }
    }

    public func ping(timeout: Duration) async throws {
        if closed { throw failure ?? SessionError.closed }
        let nonce = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pingWaiter = cont
            Task {
                do { try await self.sender.send(Frame(kind: .ping, payload: nonce).encode()) }
                catch { self.failPing(error) }
            }
            Task { try? await Task.sleep(for: timeout); self.pingTimeout() }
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
                        await ch.close(reason: .rejected)
                        _ = await ch.closeRecv(reason: .rejected)
                        self.removeChannelIfBothClosed(frame.channel, ifIdenticalTo: ch)
                    }
                }
            } else {
                await ch.close(reason: .rejected)
                _ = await ch.closeRecv(reason: .rejected)
                removeChannelIfBothClosed(frame.channel)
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
