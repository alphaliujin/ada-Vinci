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

/// POSIX socket 读。不能使用 FileHandle.read(upToCount:)：本机 Foundation
/// 对 socket 即使已有数据也会阻塞（recv 正常），shim 必须直接走 read(2)。
public func readSocket(_ handle: FileHandle, upTo maxBytes: Int = 65_536) throws -> Data? {
    var buffer = [UInt8](repeating: 0, count: maxBytes)
    while true {
        let n = Darwin.read(handle.fileDescriptor, &buffer, maxBytes)
        if n > 0 { return Data(buffer[0..<n]) }
        if n == 0 { return nil }
        if errno == EINTR { continue }
        throw UnixSocketError.systemCall("read", errno)
    }
}

public enum UnixSocketError: Error, CustomStringConvertible {
    case systemCall(String, Int32)
    case pathTooLong
    case lineTooLong
    case alreadyRunning

    public var description: String {
        switch self {
        case .systemCall(let name, let code): return "unix socket \(name) 失败（errno \(code)）"
        case .pathTooLong: return "unix socket 路径过长"
        case .lineTooLong: return "unix socket 单行过长"
        case .alreadyRunning: return "另一个 AdaLocal 实例正在运行"
        }
    }
}

/// 对端断开后再写会收到 SIGPIPE，默认处置会杀死整个进程。所有本端
/// socket 都置 SO_NOSIGPIPE，让 write(2) 返回 EPIPE 交给 Swift 抛错。
func setNoSigPipe(_ fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one,
                   socklen_t(MemoryLayout<Int32>.size))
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
    setNoSigPipe(fd)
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
    private var lockFD: Int32 = -1
    private var bound = false
    private let queue = DispatchQueue(label: "ada.local.unix.accept")

    // 进程内已成功 bind 的路径。退出时同步清理 socket 文件，覆盖
    // ⌘Q/AppleScript 等不会等待 async daemon.stop() 的终止路径；
    // 只有真正 bind 过的实例才拥有路径，启动失败者不会误删他人 socket。
    private static let ownedLock = NSLock()
    private static var ownedPaths: Set<String> = []

    public static func cleanupOwnedPath(_ path: String) {
        ownedLock.lock()
        let owned = ownedPaths.remove(path) != nil
        ownedLock.unlock()
        if owned { unlink(path) }
    }

    public init(path: String) { self.path = path }

    public func start(handler: @escaping @Sendable (FileHandle) -> Void) throws {
        // 单实例：持锁文件的生命周期锁。没有它，第二个实例会 unlink 并
        // 重新 bind 正在运行实例的 socket，把新连接全部劫走。
        let lockPath = path + ".lock"
        let lfd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard lfd >= 0 else { throw UnixSocketError.systemCall("open", errno) }
        guard flock(lfd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(lfd)
            if code == EWOULDBLOCK { throw UnixSocketError.alreadyRunning }
            throw UnixSocketError.systemCall("flock", code)
        }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            flock(lfd, LOCK_UN); close(lfd)
            throw UnixSocketError.systemCall("socket", errno)
        }
        var addr = try unixSockaddr(path)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let code = errno
            close(fd)
            flock(lfd, LOCK_UN); close(lfd)
            throw UnixSocketError.systemCall("bind", code)
        }
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            flock(lfd, LOCK_UN); close(lfd)
            throw UnixSocketError.systemCall("listen", code)
        }
        guard chmod(path, 0o600) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            flock(lfd, LOCK_UN); close(lfd)
            throw UnixSocketError.systemCall("chmod", code)
        }
        lock.lock()
        self.fd = fd
        self.lockFD = lfd
        self.bound = true
        lock.unlock()
        UnixListener.ownedLock.lock()
        UnixListener.ownedPaths.insert(path)
        UnixListener.ownedLock.unlock()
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
                setNoSigPipe(client)
                handler(FileHandle(fileDescriptor: client, closeOnDealloc: true))
            }
        }
    }

    public func stop() {
        lock.lock()
        let fd = self.fd
        let lfd = self.lockFD
        let owned = self.bound
        self.fd = -1
        self.lockFD = -1
        self.bound = false
        lock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        // 只清理自己 bind 的路径：启动失败（如已有实例）时不得误删对端的 socket。
        if owned {
            unlink(path)
            UnixListener.ownedLock.lock()
            UnixListener.ownedPaths.remove(path)
            UnixListener.ownedLock.unlock()
        }
        if lfd >= 0 {
            flock(lfd, LOCK_UN)
            close(lfd)
        }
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
