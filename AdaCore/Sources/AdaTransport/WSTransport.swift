import Foundation
import AdaProtocol

public final class WSTransport: Transport, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var closed = false

    public init(url: URL, headers: [String: String] = [:]) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        task = session.webSocketTask(with: request)
        task.resume()
    }

    public func send(_ data: Data) async throws { try await task.send(.data(data)) }

    public func receive() async throws -> Data {
        let message = try await task.receive()
        switch message {
        case .data(let data): return data
        case .string(let text): throw TransportError.unexpectedText(text)
        @unknown default: throw TransportError.unexpectedText("unknown message")
        }
    }

    public func close() async {
        guard markClosed() else { return }
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    // 在同步作用域内完成加锁：Swift 6 将 async 上下文中的 NSLock.lock/unlock 视为错误。
    private func markClosed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if closed { return false }
        closed = true
        return true
    }

    public static func probeHTTPStatus(url: URL, headers: [String: String]) async -> Int? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }
}
