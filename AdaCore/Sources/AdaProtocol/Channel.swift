import Foundation

public enum ChannelError: Error, Equatable {
    case closedPipe
    case sessionClosed
}

public actor Channel {
    public nonisolated let id: UInt32
    private unowned let session: Session

    private var sendCredit = initialWindow
    private var recvCredit = initialWindow
    private var buffer = Data()
    private var readEOF = false
    private var recvReason: CloseReason = .normal
    private var sentClose = false
    private var dead = false
    private var readWaiter: CheckedContinuation<Void, Error>?
    private var creditWaiter: CheckedContinuation<Void, Error>?

    init(id: UInt32, session: Session) {
        self.id = id
        self.session = session
    }

    public func write(_ data: Data) async throws {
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
            try await withCheckedThrowingContinuation { readWaiter = $0 }
        }
    }

    public func close(reason: CloseReason = .normal) async {
        if sentClose { return }
        sentClose = true
        creditWaiter?.resume(throwing: ChannelError.closedPipe)
        creditWaiter = nil
        try? await session.sendFrame(Frame(kind: .close, channel: id, payload: closeReasonData(reason)))
        if readEOF { await session.removeChannelIfBothClosed(id) }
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
            try await withCheckedThrowingContinuation { creditWaiter = $0 }
        }
    }

    func deliver(_ data: Data) async throws {
        if readEOF { return }
        guard recvCredit >= data.count else {
            throw ProtocolError.violation("流控超收")
        }
        recvCredit -= data.count
        buffer.append(data)
        readWaiter?.resume()
        readWaiter = nil
    }

    func closeRecv(reason: CloseReason) -> Bool {
        readEOF = true
        recvReason = reason
        readWaiter?.resume()
        readWaiter = nil
        return sentClose
    }

    func addCredit(_ n: Int) {
        sendCredit += n
        creditWaiter?.resume()
        creditWaiter = nil
    }

    func kill() {
        dead = true
        creditWaiter?.resume(throwing: ChannelError.sessionClosed)
        creditWaiter = nil
        readWaiter?.resume(throwing: ChannelError.sessionClosed)
        readWaiter = nil
    }
}
