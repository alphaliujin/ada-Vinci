import Foundation
import Darwin
import AdaProtocol

public struct ProcessEntry: Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let cpu: Double
    public let memBytes: Int64
    public init(pid: Int32, name: String, cpu: Double, memBytes: Int64) {
        self.pid = pid; self.name = name; self.cpu = cpu; self.memBytes = memBytes
    }
}

public struct SystemInfoEntry: Sendable, Equatable {
    public let os: String
    public let arch: String
    public let hostname: String
    public let loadAvg: [Double]?
    public let uptimeSec: Int
    public init(os: String, arch: String, hostname: String, loadAvg: [Double]?, uptimeSec: Int) {
        self.os = os; self.arch = arch; self.hostname = hostname
        self.loadAvg = loadAvg; self.uptimeSec = uptimeSec
    }
}

public enum SystemToolError: Error, Equatable {
    case notFound
    case posix(Int32)
}

public protocol SystemCollector: Sendable {
    func listProcesses() async throws -> [ProcessEntry]
    func killProcess(pid: Int32) async throws
    func systemInfo() async throws -> SystemInfoEntry
}

private struct KillParams: Decodable {
    let pid: Int32
}

/// ps 子进程的线程安全状态。取消与启动之间不允许有竞态窗口：
/// 取消若发生在启动前必须抑制启动，若发生在启动后必须终止进程。
private final class PSProcessState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    /// 在锁内完成「检查取消 + 启动」，取消方无法插入这两步之间。
    /// 返回 false 表示已取消，进程未启动。
    func start(_ process: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        try process.run()
        self.process = process
        return true
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let process = self.process
        lock.unlock()
        if let process, process.isRunning { process.terminate() }
    }
}

public final class DarwinSystemCollector: SystemCollector, @unchecked Sendable {
    public init() {}

    public func listProcesses() async throws -> [ProcessEntry] {
        let output = try await runPS()
        var entries: [ProcessEntry] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count == 4,
                  let pid = Int32(fields[0]),
                  let cpu = Double(fields[1]),
                  let rssKB = Int64(fields[2]) else { continue }
            let name = (String(fields[3]) as NSString).lastPathComponent
            entries.append(ProcessEntry(pid: pid, name: name, cpu: cpu, memBytes: rssKB * 1024))
        }
        return entries.sorted { $0.pid < $1.pid }
    }

    public func killProcess(pid: Int32) async throws {
        if kill(pid, SIGKILL) == 0 { return }
        switch errno {
        case ESRCH: throw SystemToolError.notFound
        case EPERM: throw SystemToolError.posix(EPERM)
        default: throw SystemToolError.posix(errno)
        }
    }

    public func systemInfo() async throws -> SystemInfoEntry {
        var host = [CChar](repeating: 0, count: 256)
        gethostname(&host, host.count)
        let hostname = String(cString: host)
        var loads = [Double](repeating: 0, count: 3)
        let loadCount = loads.withUnsafeMutableBufferPointer { buffer in
            getloadavg(buffer.baseAddress, 3)
        }
        let loadAvg: [Double]? = loadCount == 3 ? loads : nil
        #if arch(arm64)
        let arch = "arm64"
        #else
        // Go runtime.GOARCH 对 x86_64 报 "amd64"，保持跨端契约一致。
        let arch = "amd64"
        #endif
        return SystemInfoEntry(
            os: "macos",
            arch: arch,
            hostname: hostname,
            loadAvg: loadAvg,
            uptimeSec: Int(ProcessInfo.processInfo.systemUptime))
    }

    private static let psQueue = DispatchQueue(label: "ada.sys.ps")

    /// 阻塞式 Process 等待不得占用 Swift 协作线程池（会钉死并发 worker）：
    /// 整个 run/read/wait 放到独立串行队列，经 checked continuation 桥回；
    /// 取消时终止正在运行的 ps。
    private func runPS() async throws -> String {
        if Task.isCancelled { throw CancellationError() }
        let state = PSProcessState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                Self.psQueue.async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/ps")
                    process.arguments = ["-axo", "pid=,pcpu=,rss=,comm="]
                    let out = Pipe()
                    process.standardOutput = out
                    // 不读取的 stderr Pipe 在输出超过 64 KiB 时会阻塞子进程，
                    // 直接丢弃即可（ps 的 stderr 无契约意义）。
                    process.standardError = FileHandle.nullDevice
                    do {
                        guard try state.start(process) else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                    } catch {
                        continuation.resume(throwing: SystemToolError.posix(ECHILD))
                        return
                    }
                    // 先读到 EOF 再 wait，避免 64 KiB 管道缓冲写满导致死锁。
                    let data = out.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    if state.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard process.terminationStatus == 0 else {
                        continuation.resume(throwing: SystemToolError.posix(process.terminationStatus))
                        return
                    }
                    continuation.resume(returning: String(decoding: data, as: UTF8.self))
                }
            }
        } onCancel: {
            state.cancel()
        }
    }
}

public func registerSystemTools(_ registry: inout ToolRegistry,
                                collector: SystemCollector = DarwinSystemCollector()) {
    registry.register(Tool(
        name: "process_list",
        description: "进程列表（pid/name/cpu%/RSS）",
        schemaJSON: #"{"type":"object","properties":{}}"#
    ) { _, _ in
        do {
            let entries = try await collector.listProcesses()
            return ["processes": entries.map { entry -> [String: Any] in
                ["pid": Int(entry.pid), "name": entry.name,
                 "cpu": entry.cpu, "memBytes": Int(entry.memBytes)]
            }]
        } catch {
            throw RPCError(code: -32603, message: "采集失败: \(error)")
        }
    })

    registry.register(Tool(
        name: "process_kill",
        description: "结束进程（单 PID，非树）",
        schemaJSON: #"{"type":"object","required":["pid"],"properties":{"pid":{"type":"integer"}}}"#
    ) { args, _ in
        // 严格解码：NSNumber.int32Value 会把 true/1.9/64 位溢出静默截断为
        // “合法” pid（可能 SIGKILL 无关进程）；Go 对这类输入一律 -32602。
        let params: KillParams
        do {
            params = try JSONDecoder().decode(KillParams.self, from: args)
        } catch {
            throw RPCError(code: -32602, message: "pid 必填且为正")
        }
        guard params.pid > 0 else {
            throw RPCError(code: -32602, message: "pid 必填且为正")
        }
        do {
            try await collector.killProcess(pid: params.pid)
            return ["killed": true]
        } catch SystemToolError.notFound {
            throw RPCError(code: -32003, message: "进程不存在")
        } catch {
            throw RPCError(code: -32603, message: "结束进程失败: \(error)")
        }
    })

    registry.register(Tool(
        name: "system_info",
        description: "系统信息",
        schemaJSON: #"{"type":"object","properties":{}}"#
    ) { _, _ in
        do {
            let info = try await collector.systemInfo()
            var result: [String: Any] = [
                "os": info.os, "arch": info.arch,
                "hostname": info.hostname, "uptimeSec": info.uptimeSec,
            ]
            if let loadAvg = info.loadAvg { result["loadAvg"] = loadAvg }
            return result
        } catch {
            throw RPCError(code: -32603, message: "采集失败: \(error)")
        }
    })

    registry.register(Tool(
        name: "system_keep_awake",
        description: "保持 Windows 唤醒并防止自动锁屏（仅 Windows agent 支持）",
        schemaJSON: #"{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["on","off","status","wake"]},"durationSec":{"type":"integer","minimum":1,"maximum":86400,"default":1800}}}"#
    ) { _, _ in
        throw RPCError(code: -32603, message: "system_keep_awake 仅 Windows agent 支持")
    })
}
