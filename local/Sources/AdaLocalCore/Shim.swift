import Foundation

public enum Shim {
    /// mcp 模式的 stdio↔unix socket 桥接：连接 daemon（未运行时拉起 App），
    /// 发送 hello 后双向转发，socket 关闭即退出（即使 stdin 仍打开）。
    public static func run(socketPath: String = LocalPaths.socketPath,
                           appPath: String? = Shim.appBundlePath()) -> Int32 {
        let handle: FileHandle
        do {
            handle = try connectOrLaunch(socketPath: socketPath, appPath: appPath)
        } catch {
            FileHandle.standardError.write(Data(("无法连接 AdaLocal daemon: \(error)\n").utf8))
            return 2
        }
        do {
            var hello = try JSONSerialization.data(withJSONObject: ["type": "mcp"])
            hello.append(0x0a)
            try handle.write(contentsOf: hello)
        } catch {
            FileHandle.standardError.write(Data("发送 hello 失败\n".utf8))
            return 2
        }

        DispatchQueue.global().async {
            let stdin = FileHandle.standardInput
            while true {
                let data: Data?
                do { data = try readSocket(stdin) } catch { break }
                guard let data else { break }
                guard (try? handle.write(contentsOf: data)) != nil else { break }
            }
            // 半关闭写方向：daemon 读到 EOF 后取消在途请求、写完响应并关闭连接。
            // 不能直接 exit——那会把仍在途的响应截断。守护超时兜底防止对端不关。
            _ = shutdown(handle.fileDescriptor, SHUT_WR)
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { exit(0) }
        }
        while true {
            let data: Data?
            do { data = try readSocket(handle) } catch { break }
            guard let data else { break }
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
        return 0
    }

    /// 当前 App bundle 路径；通过 `ADA_LOCAL_APP` 覆盖（开发期）。
    public static func appBundlePath() -> String? { LocalPaths.appBundlePath() }

    private static func connectOrLaunch(socketPath: String, appPath: String?) throws -> FileHandle {
        if let handle = try? connectUnixSocket(path: socketPath) { return handle }
        if let appPath {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", appPath]
            try? process.run()
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let handle = try? connectUnixSocket(path: socketPath) { return handle }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw UnixSocketError.systemCall("connect", ENOENT)
    }
}
