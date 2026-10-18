import Foundation
import Darwin

/// CLI 命令的响应：`ok=false` 时 `error` 为可读错误，`data` 为 JSON 可序列化值。
public struct CLIResponse {
    public let ok: Bool
    public let data: Any?
    public let error: String?

    public init(ok: Bool, data: Any?, error: String?) {
        self.ok = ok
        self.data = data
        self.error = error
    }
}

public enum CLIClient {
    /// 连接 daemon；未运行时尝试通过 LaunchServices 打开 App，并轮询 socket 直到超时。
    /// 同步实现（CLI 启动路径），调用方应在后台线程等待。
    public static func ensureDaemon(socketPath: String = LocalPaths.socketPath,
                                    appPath: String? = LocalPaths.appBundlePath(),
                                    timeout: Duration = .seconds(10)) throws -> FileHandle {
        if let handle = try? connectUnixSocket(path: socketPath) { return handle }
        if let appPath {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", appPath]
            try? process.run()
        }
        let deadline = Date().addingTimeInterval(TimeInterval(timeout.components.seconds))
        while Date() < deadline {
            if let handle = try? connectUnixSocket(path: socketPath) { return handle }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw UnixSocketError.systemCall("connect", ENOENT)
    }

    /// 一次性 CLI 请求：hello + 单个命令，读回单行 JSON 响应。
    public static func request(_ payload: [String: Any],
                               socketPath: String = LocalPaths.socketPath) async throws -> CLIResponse {
        let handle = try ensureDaemon(socketPath: socketPath)
        let connection = UnixConnection(handle: handle)
        defer { Task { await connection.close() } }
        try await connection.writeLine(["type": "cli"])
        try await connection.writeLine(payload)
        guard let line = try await connection.readLine(),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            throw UnixSocketError.systemCall("read", EIO)
        }
        return CLIResponse(ok: object["ok"] as? Bool ?? false,
                           data: object["data"], error: object["error"] as? String)
    }
}
