import Foundation
import Darwin

/// accept(2) 失败后的处置。daemon 的控制面不能因为瞬态错误永久退出：
/// 客户端在 accept 前断开（ECONNABORTED）、fd 暂时耗尽（EMFILE/ENFILE）
/// 都应继续接受后续连接；只有 listener 已被 stop()（EBADF/EINVAL）
/// 或未知错误才结束循环。
enum AcceptDisposition: Equatable {
    case continueImmediately
    case retryLater
    case stop
}

/// 纯函数：把 accept 的 errno 映射为循环处置，便于单测覆盖各 errno。
func acceptErrorDisposition(_ code: Int32) -> AcceptDisposition {
    switch code {
    case EINTR, ECONNABORTED:
        return .continueImmediately
    case EMFILE, ENFILE:
        return .retryLater
    default:
        // EBADF/EINVAL 对应 stop() 关闭 listener；其余未知错误同样退出。
        return .stop
    }
}

public enum UnixSocketError: Error, CustomStringConvertible {
    case systemCall(String, Int32)
    case pathTooLong
    case lineTooLong

    public var description: String {
        switch self {
        case .systemCall(let name, let code): return "unix socket \(name) 失败（errno \(code)）"
        case .pathTooLong: return "unix socket 路径过长"
        case .lineTooLong: return "unix socket 单行过长"
        }
    }
}

private func unixSockaddr(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        throw UnixSocketError.pathTooLong
    }
    path.withCString { src in
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            let count = min(strlen(src), dst.count - 1)
            dst.copyBytes(from: UnsafeRawBufferPointer(start: src, count: count))
        }
    }
    return addr
}

public func connectUnixSocket(path: String) throws -> FileHandle {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw UnixSocketError.systemCall("socket", errno) }
    var addr = try unixSockaddr(path)
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else {
        let code = errno
        close(fd)
        throw UnixSocketError.systemCall("connect", code)
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

public final class UnixListener: @unchecked Sendable {
    private let path: String
    private let lock = NSLock()
    private var fd: Int32 = -1
    private let queue = DispatchQueue(label: "ada.local.unix.accept")

    public init(path: String) { self.path = path }

    public func start(handler: @escaping @Sendable (FileHandle) -> Void) throws {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixSocketError.systemCall("socket", errno) }
        var addr = try unixSockaddr(path)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let code = errno
            close(fd)
            throw UnixSocketError.systemCall("bind", code)
        }
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            throw UnixSocketError.systemCall("listen", code)
        }
        guard chmod(path, 0o600) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw UnixSocketError.systemCall("chmod", code)
        }
        lock.lock()
        self.fd = fd
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            while true {
                self.lock.lock()
                let serverFD = self.fd
                self.lock.unlock()
                if serverFD < 0 { return }
                let client = accept(serverFD, nil, nil)
                if client < 0 {
                    switch acceptErrorDisposition(errno) {
                    case .continueImmediately:
                        continue
                    case .retryLater:
                        // EMFILE/ENFILE：短暂退避，等其他连接释放 fd 后重试。
                        Thread.sleep(forTimeInterval: 0.05)
                        continue
                    case .stop:
                        return
                    }
                }
                handler(FileHandle(fileDescriptor: client, closeOnDealloc: true))
            }
        }
    }

    public func stop() {
        lock.lock()
        let fd = self.fd
        self.fd = -1
        lock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        unlink(path)
    }
}

public actor UnixConnection {
    private let handle: FileHandle
    private var buffer = Data()
    private var iterator: AsyncStream<Data>.Iterator
    private let continuation: AsyncStream<Data>.Continuation

    public init(handle: FileHandle) {
        self.handle = handle
        let (stream, cont) = AsyncStream<Data>.makeStream()
        self.iterator = stream.makeAsyncIterator()
        self.continuation = cont
        handle.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                cont.finish()
            } else {
                cont.yield(data)
            }
        }
    }

    // `AsyncStream.Iterator.next()` is mutating+async, which Swift 6 forbids on an
    // actor-isolated stored property. Copy it into a local, await there, write back.
    private func nextChunk() async -> Data? {
        var current = iterator
        let chunk = await current.next()
        iterator = current
        return chunk
    }

    public func readLine(maxLine: Int = 1 << 20) async throws -> Data? {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return line
            }
            if buffer.count > maxLine { throw UnixSocketError.lineTooLong }
            guard let chunk = await nextChunk() else {
                guard !buffer.isEmpty else { return nil }
                let line = buffer
                buffer.removeAll()
                return line
            }
            buffer.append(chunk)
        }
    }

    public func write(_ data: Data) async throws {
        try handle.write(contentsOf: data)
    }

    public func writeLine(_ object: [String: Any]) async throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0a)
        try handle.write(contentsOf: data)
    }

    public func close() {
        handle.readabilityHandler = nil
        continuation.finish()
        try? handle.close()
    }
}
