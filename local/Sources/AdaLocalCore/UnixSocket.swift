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

/// 单消费者按需读的唤醒闸门：UnixConnection（actor）与 DispatchSourceRead
/// 事件回调共享的线程安全等待者队列。事件回调只负责取出并唤醒一个等待者
/// （不读数据），真正的 recv 由被唤醒的等待者回到 actor 上执行，避免跨隔离
/// 域数据竞争。无等待者时挂起 source：内核缓冲积满后对端 write 阻塞，形成
/// 真实背压；下一个等待者注册时再恢复。
private final class UnixReadGate: @unchecked Sendable {
    private let lock = NSLock()
    /// 等待者恢复类型：.success(Data()) 可读、.success(nil) EOF/关闭、
    /// .failure(CancellationError()) 任务取消——三类唤醒互斥，各只发生一次。
    private var waiters: [UUID: CheckedContinuation<Result<Data?, Error>, Never>] = [:]
    private var source: DispatchSourceRead?
    private var suspended = true  // source 创建即挂起，首个等待者注册时恢复
    private var closed = false

    func setSource(_ source: DispatchSourceRead) {
        lock.lock(); self.source = source; lock.unlock()
    }

    /// 注册等待者。返回 false 表示连接已关闭，调用方应立即以 nil（EOF）恢复。
    func register(_ id: UUID,
                  _ continuation: CheckedContinuation<Result<Data?, Error>, Never>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if closed { return false }
        waiters[id] = continuation
        if suspended {
            suspended = false
            source?.resume()
        }
        return true
    }

    /// DispatchSourceRead 事件回调（actor 外）：唤醒一个等待者；
    /// 等待者清空时挂起 source，停止接收事件。
    func signalReadable() {
        var toResume: CheckedContinuation<Result<Data?, Error>, Never>?
        lock.lock()
        if let first = waiters.first {
            waiters.removeValue(forKey: first.key)
            toResume = first.value
        }
        if waiters.isEmpty && !suspended {
            suspended = true
            source?.suspend()
        }
        lock.unlock()
        toResume?.resume(returning: .success(Data()))  // 空 Data = “可读，回去 recv”
    }

    /// 任务取消：以 CancellationError 唤醒指定等待者。等待者已被事件或
    /// close() 摘除时为空操作（幂等）——“先摘除后恢复”保证恰好恢复一次。
    func cancelWaiter(id: UUID) {
        lock.lock()
        let waiter = waiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(returning: .failure(CancellationError()))
    }

    /// close()：取消 source，以 nil（EOF）唤醒全部等待者。
    /// 释放 source 前必须先平衡挂起计数（dispatch 禁止释放仍挂起的对象）。
    func close() {
        lock.lock()
        closed = true
        let source = self.source
        self.source = nil
        let wasSuspended = suspended
        suspended = false
        let waiters = self.waiters
        self.waiters.removeAll()
        lock.unlock()
        if let source {
            if wasSuspended { source.resume() }
            source.cancel()
        }
        for continuation in waiters.values {
            continuation.resume(returning: .success(nil))
        }
    }

    /// deinit 兜底：仅取消 source。不唤醒等待者——有等待者时调用方任务必然
    /// 持有 actor，deinit 不可能发生。
    func cancelSource() {
        lock.lock()
        let source = self.source
        self.source = nil
        let wasSuspended = suspended
        suspended = false
        lock.unlock()
        if let source {
            if wasSuspended { source.resume() }
            source.cancel()
        }
    }
}

public actor UnixConnection {
    private let handle: FileHandle
    private let gate = UnixReadGate()
    private var buffer = Data()
    private var pendingEOF = false
    private var isClosed = false

    public init(handle: FileHandle) {
        self.handle = handle
        let source = DispatchSource.makeReadSource(
            fileDescriptor: handle.fileDescriptor,
            queue: DispatchQueue(label: "ada.local.unix.read.\(handle.fileDescriptor)"))
        gate.setSource(source)
        source.setEventHandler { [gate] in
            gate.signalReadable()
        }
        // 不 resume：无读取需求时保持挂起，内核缓冲积满即对端背压。
    }

    deinit {
        // 未经 close() 直接丢弃连接时，取消 source 释放事件注册与队列。
        gate.cancelSource()
    }

    /// 等待可读事件；被唤醒后在 actor 上执行 recv（每次最多 64 KiB）。
    /// 返回 nil 表示 EOF/已关闭，空 Data 表示虚假唤醒（调用方重新等待）；
    /// 等待期间任务被取消则抛 CancellationError。
    private func waitAndRead(id: UUID) async throws -> Data? {
        let wake: Result<Data?, Error> = await withCheckedContinuation { continuation in
            if !gate.register(id, continuation) {
                continuation.resume(returning: .success(nil))
            }
        }
        switch wake {
        case .success(let data?):
            guard !isClosed else { return nil }  // close 抢先于被唤醒的 recv
            return try recvChunk()
        case .success(nil):
            return nil
        case .failure:
            throw CancellationError()
        }
    }

    /// 摘除挂起中的等待者。onCancel 是同步非隔离回调，经非结构化 Task
    /// 回到 actor 上执行（gate 自带 NSLock，统一走 actor 保持隔离域简单）。
    private func cancelWaiter(id: UUID) {
        gate.cancelWaiter(id: id)
    }

    private func recvChunk() throws -> Data? {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = Darwin.recv(handle.fileDescriptor, &chunk, chunk.count, MSG_DONTWAIT)
            if n > 0 { return Data(chunk[0..<n]) }
            if n == 0 { return nil }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return Data() }
            throw UnixSocketError.systemCall("recv", errno)
        }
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
            if pendingEOF || isClosed {
                guard !buffer.isEmpty else { return nil }
                let line = buffer
                buffer.removeAll()
                return line
            }
            let id = UUID()
            let chunk = try await withTaskCancellationHandler {
                try await waitAndRead(id: id)
            } onCancel: {
                // 任务取消时摘除自家等待者：若已注册即被以 CancellationError
                // 唤醒；尚未注册/已被事件摘除则为空操作，等待者恰好恢复一次。
                Task { [weak self] in
                    await self?.cancelWaiter(id: id)
                }
            }
            guard let chunk else {
                pendingEOF = true
                continue
            }
            if chunk.isEmpty { continue }  // 虚假唤醒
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
        guard !isClosed else { return }
        isClosed = true
        gate.close()
        try? handle.close()
    }
}
