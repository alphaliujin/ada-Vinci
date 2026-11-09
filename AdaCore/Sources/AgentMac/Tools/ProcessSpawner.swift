import Foundation
import Darwin

public struct SpawnedProcess {
    public let pid: pid_t
    public let stdout: FileHandle
    public let stderr: FileHandle
}

public enum SpawnError: Error {
    case pipeFailed
    case posix(Int32)
}

/// 以 `/bin/sh -c` 启动命令：
/// - 子进程自成进程组（pgid = pid），便于 `killTree` 整树终止；
/// - stdout/stderr 各自通过管道回传；
/// - 子进程仅继承 stdin/stdout/stderr，其余 fd 由 CLOEXEC_DEFAULT 关闭。
public func spawnShell(commandLine: String, cwd: String?, env overrides: [String: String]) throws -> SpawnedProcess {
    var outFD: [Int32] = [-1, -1]
    var errFD: [Int32] = [-1, -1]
    guard pipe(&outFD) == 0 else { throw SpawnError.pipeFailed }
    guard pipe(&errFD) == 0 else {
        close(outFD[0]); close(outFD[1])
        throw SpawnError.pipeFailed
    }
    // 子进程 stdin 重定向自 /dev/null（Go exec.Cmd 的 nil Stdin 行为）：
    // 否则子进程会继承 agent 的 stdin，与宿主抢输入甚至挂起读取方。
    // 注意 nullFD 必须保持打开到 posix_spawn 返回（内核会校验 action 中的 fd）。
    let nullFD = open("/dev/null", O_RDONLY)
    defer {
        close(outFD[1]); close(errFD[1])
        if nullFD >= 0 { close(nullFD) }
    }

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, outFD[1], STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, errFD[1], STDERR_FILENO)
    if nullFD >= 0 {
        posix_spawn_file_actions_adddup2(&actions, nullFD, STDIN_FILENO)
        // nullFD 恰好是 0（agent stdin 已关闭）时 dup2 到自身即可豁免 CLOEXEC_DEFAULT，不 close。
        if nullFD != STDIN_FILENO {
            posix_spawn_file_actions_addclose(&actions, nullFD)
        }
    }
    for fd in [outFD[0], outFD[1], errFD[0], errFD[1]] {
        posix_spawn_file_actions_addclose(&actions, fd)
    }
    if let cwd { _ = posix_spawn_file_actions_addchdir_np(&actions, cwd) }

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attr, 0)

    var environment = ProcessInfo.processInfo.environment
    for (key, value) in overrides { environment[key] = value }
    var argv: [UnsafeMutablePointer<CChar>?] = ["/bin/sh", "-c", commandLine].map { strdup($0) }
    argv.append(nil)
    var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
    envp.append(nil)
    defer {
        argv.forEach { free($0) }
        envp.forEach { free($0) }
    }

    var pid: pid_t = 0
    let rc = argv.withUnsafeMutableBufferPointer { argvBuf in
        envp.withUnsafeMutableBufferPointer { envBuf in
            posix_spawn(&pid, "/bin/sh", &actions, &attr, argvBuf.baseAddress, envBuf.baseAddress)
        }
    }
    guard rc == 0 else {
        close(outFD[0]); close(errFD[0])
        throw SpawnError.posix(rc)
    }
    return SpawnedProcess(
        pid: pid,
        stdout: FileHandle(fileDescriptor: outFD[0], closeOnDealloc: true),
        stderr: FileHandle(fileDescriptor: errFD[0], closeOnDealloc: true)
    )
}

/// 等待子进程并返回退出码；被信号终止时返回负的信号值。
public func waitExitCode(_ pid: pid_t) -> Int32 {
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 {
        if errno == EINTR { continue }
        return -1
    }
    if status & 0x7f == 0 { return (status >> 8) & 0xff }
    return -(status & 0x7f)
}

/// 子进程以自身为进程组组长启动，负 pid 可一次终止整棵进程树。
public func killTree(_ pid: pid_t) {
    _ = kill(-pid, SIGKILL)
}
