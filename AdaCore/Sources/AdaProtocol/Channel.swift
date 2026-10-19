import Foundation

public enum ChannelError: Error, Equatable {
    case closedPipe
    case sessionClosed
}

public actor Channel {
    public nonisolated let id: UInt32

    /// 强引用而非 unowned：调用方可能在 Session 关闭后仍持有 Channel 并调用
    /// `close()`/`read()`，unowned 会在 Session 释放后 trap。
    /// Session.finish 先清空 channels 表再 kill，Channel 只由外部调用方持有，
    /// 因此该强引用不会形成无法回收的循环。
    private let session: Session

    private var sendCredit = initialWindow
    private var recvCredit = initialWindow
    private var buffer = Data()
    private var readEOF = false
    private var recvReason: CloseReason = .normal
    private var sentClose = false
    private var dead = false

    // 多个调用者可能并发等待；每个等待者都必须在唤醒时被恢复，
    // 且写调用之间必须整体串行化（单写闸门 + 排队）。
    // 读等待者带身份：任务取消时需要精确移除自己，避免误唤醒他人。
    private struct ReadWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }
    private var readWaiters: [ReadWaiter] = []
    private var creditWaiters: [CheckedContinuation<Void, Error>] = []
    private var writing = false
    private var writeWaiters: [CheckedContinuation<Void, Error>] = []

    init(id: UInt32, session: Session) {
        self.id = id
        self.session = session
    }

    public func write(_ data: Data) async throws {
        try await acquireWrite()
        defer { releaseWrite() }
        var offset = 0
        while offset < data.count {
            let n = try await reserveCredit(want: data.count - offset)
            let start = data.startIndex + offset
            let chunk = data.subdata(in: start..<(start + n))
            try await session.sendFrame(Frame(kind: .data, channel: id, payload: chunk))
            offset += n
        }
    }

    public func read(max: Int = 65_536) async throws -> Data? {
        while true {
            try Task.checkCancellation()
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
            // CLOSE 只关闭发送方向，本地 readWaiters 不会被唤醒；任务取消
            // （如 initialize 超时后 reader.cancel()）必须自己能摘除等待者，
            // 否则该 continuation 会永久悬挂并强引用整个会话。
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if dead {
                        cont.resume(throwing: ChannelError.sessionClosed)
                    } else if readEOF {
                        cont.resume()
                    } else if Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                    } else {
                        readWaiters.append(ReadWaiter(id: waiterID, continuation: cont))
                    }
                }
            } onCancel: {
                Task { await self.cancelReadWaiter(waiterID) }
            }
        }
    }

    private func cancelReadWaiter(_ id: UUID) {
        guard let index = readWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = readWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    public func close(reason: CloseReason = .normal) async {
        if sentClose { return }
        sentClose = true
        // 本端不再发送：唤醒所有阻塞的写者。读方向仍保持半关闭语义，
        // 因此不唤醒 readWaiters（对端仍可继续发数据）。
        wakeCredit(ChannelError.closedPipe)
        wakeWrite(ChannelError.closedPipe)
        try? await session.sendFrame(Frame(kind: .close, channel: id, payload: closeReasonData(reason)))
        if readEOF { await session.removeChannelIfBothClosed(id) }
    }

    /// 关闭发送方向并排空对端在途 DATA（归还 WINDOW 信用），直至对端 CLOSE
    /// 或宽限期结束。CLOSE 是半关闭：只发 CLOSE 而不读，会让对端（relay 泵）
    /// 在窗口耗尽后永久阻塞。宽限期防止恶意对端无限发送。
    public func closeAndDrain(reason: CloseReason = .normal, grace: Duration = .seconds(2)) async {
        await close(reason: reason)
        await drain(grace: grace)
    }

    /// 读空并归还信用；宽限期到后 kill 唤醒阻塞的读，保证一定返回。
    public func drain(grace: Duration = .seconds(2)) async {
        let killer = Task { [weak self] in
            do { try await Task.sleep(for: grace) } catch { return }
            await self?.kill()
        }
        while (try? await read()) != nil {}
        killer.cancel()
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
            try await withCheckedThrowingContinuation { creditWaiters.append($0) }
        }
    }

    // MARK: - 写闸门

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

    // MARK: - 等待者唤醒

    private func wakeRead(_ error: Error? = nil) {
        while !readWaiters.isEmpty {
            let w = readWaiters.removeFirst()
            if let error { w.continuation.resume(throwing: error) } else { w.continuation.resume() }
        }
    }

    private func wakeCredit(_ error: Error? = nil) {
        while !creditWaiters.isEmpty {
            let w = creditWaiters.removeFirst()
            if let error { w.resume(throwing: error) } else { w.resume() }
        }
    }

    private func wakeWrite(_ error: Error) {
        while !writeWaiters.isEmpty {
            writeWaiters.removeFirst().resume(throwing: error)
        }
    }

    // MARK: - Session 回调

    func deliver(_ data: Data) async throws {
        if readEOF { return }
        guard recvCredit >= data.count else {
            throw ProtocolError.violation("流控超收")
        }
        recvCredit -= data.count
        buffer.append(data)
        wakeRead()
    }

    func closeRecv(reason: CloseReason) -> Bool {
        readEOF = true
        recvReason = reason
        wakeRead()
        return sentClose
    }

    func addCredit(_ n: Int) {
        sendCredit += n
        wakeCredit()
    }

    func kill() {
        dead = true
        wakeCredit(ChannelError.sessionClosed)
        wakeRead(ChannelError.sessionClosed)
        wakeWrite(ChannelError.sessionClosed)
    }
}
