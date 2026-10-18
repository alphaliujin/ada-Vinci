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

public final class DarwinSystemCollector: SystemCollector, @unchecked Sendable {
    public init() {}

    public func listProcesses() async throws -> [ProcessEntry] {
        let output = try runPS()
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
        let arch = "x86_64"
        #endif
        return SystemInfoEntry(
            os: "macos",
            arch: arch,
            hostname: hostname,
            loadAvg: loadAvg,
            uptimeSec: Int(ProcessInfo.processInfo.systemUptime))
    }

    private func runPS() throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,pcpu=,rss=,comm="]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        do { try process.run() } catch {
            throw SystemToolError.posix(ECHILD)
        }
        // 先读到 EOF 再 wait，避免 64 KiB 管道缓冲写满导致死锁。
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SystemToolError.posix(process.terminationStatus)
        }
        return String(decoding: data, as: UTF8.self)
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
        let object = ((try? JSONSerialization.jsonObject(with: args)) as? [String: Any]) ?? [:]
        guard let pid = (object["pid"] as? NSNumber)?.int32Value, pid > 0 else {
            throw RPCError(code: -32602, message: "pid 必填且为正")
        }
        do {
            try await collector.killProcess(pid: pid)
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
}
