import Darwin
import Foundation

public enum InstanceLockError: Error, Equatable {
    case alreadyRunning
    case systemCall(String, Int32)
}

/// 进程级单实例锁：flock 独占锁，进程退出（含崩溃）时由内核释放，
/// 不会留下需要人工清理的陈旧锁。锁文件本身不删除：删除旧文件再重建会让
/// 两个进程各持一个 inode 的锁。
public final class InstanceLock: @unchecked Sendable {
    private let path: String
    private var fd: Int32

    /// 非阻塞获取独占锁；已被其他实例持有时抛 .alreadyRunning。
    public static func acquire(path: String) throws -> InstanceLock {
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw InstanceLockError.systemCall("open", errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw InstanceLockError.alreadyRunning
            }
            throw InstanceLockError.systemCall("flock", code)
        }
        return InstanceLock(path: path, fd: fd)
    }

    private init(path: String, fd: Int32) {
        self.path = path
        self.fd = fd
    }

    /// 释放锁（幂等）。
    public func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit { release() }
}
