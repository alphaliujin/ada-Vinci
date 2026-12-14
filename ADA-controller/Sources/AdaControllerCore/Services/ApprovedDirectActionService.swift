// ApprovedDirectActionService.swift
// 直连工具的真实执行：只接受用户在 App 内批准过的不可变操作。
//
// 覆盖 11 个工具（system_keep_awake 仅 Windows agent 支持，直连返回不支持），
// 结果 JSON 与 internal/execengine 的契约一致。
// 后台探活不会调用本类型；它只消费 ApprovedDirectAction（由审批门闩一次性产出）。
// 所有远端命令都经 DirectSSHRunner（应用自有 known_hosts、密码 FIFO）执行。

import Foundation

/// 已批准操作的执行结果（JSON 对象），由审批通道回传给 helper。
public struct DirectActionResult: Sendable, Equatable {
    public var json: Data

    public init(json: Data) {
        self.json = json
    }
}

/// 直连工具错误（消息为中文，不含密码）。
public enum DirectToolError: Error, Equatable, Sendable {
    case invalidArguments(String)
    case machineRemoved
    case passwordMissing(String)
    case unsupportedPlatform(String)
    case unsupportedTool(String)
    case notFound(String)
    case notRegular(String)
    case directoryNotEmpty(String)
    case connection(String)
    case timeout(String)
    case remote(String)
}

extension DirectToolError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidArguments(let message): return message
        case .machineRemoved: return "直连机器已被删除，拒绝执行"
        case .passwordMissing(let name):
            return "直连机器「\(name)」使用密码认证，但钥匙串中没有密码"
        case .unsupportedPlatform(let platform):
            return "暂不支持该直连主机平台（\(platform)）：目前仅支持 Linux 与 macOS"
        case .unsupportedTool(let tool):
            return "\(tool) 仅 Windows agent 支持"
        case .notFound(let path): return "目标不存在: \(path)"
        case .notRegular(let path): return "仅支持普通文件: \(path)"
        case .directoryNotEmpty(let path):
            return "目录非空，v1 不支持递归删除: \(path)"
        case .connection(let message): return message
        case .timeout(let message): return message
        case .remote(let message): return message
        }
    }
}

/// 每台机器只探测一次远端平台。
private actor DirectPlatformCache {
    private var platforms: [UUID: DirectPlatform] = [:]

    func platform(for machine: DirectMachine, password: String?,
                  runner: DirectSSHRunner) async throws -> DirectPlatform {
        if let cached = platforms[machine.id] { return cached }
        let result = try await runner.run(machine: machine,
                                          password: password,
                                          script: "uname -s",
                                          timeout: .seconds(10))
        if result.timedOut {
            throw DirectToolError.timeout("检测远端平台超时")
        }
        try ApprovedDirectActionService.throwIfConnectionFailure(result)
        let value = String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let platform: DirectPlatform
        switch value {
        case "Linux": platform = .linux
        case "Darwin": platform = .darwin
        default:
            throw DirectToolError.unsupportedPlatform(value.isEmpty ? "未知" : value)
        }
        platforms[machine.id] = platform
        return platform
    }
}

/// 直连工具执行器。
public struct ApprovedDirectActionService: Sendable {
    public typealias MachineProvider = @Sendable (UUID) -> DirectMachine?
    public typealias PasswordProvider = @Sendable (UUID) throws -> String?

    private let machineProvider: MachineProvider
    private let passwordProvider: PasswordProvider
    private let runner: DirectSSHRunner
    private let platformCache = DirectPlatformCache()

    public init(machineProvider: @escaping @Sendable (UUID) -> DirectMachine?,
                passwordProvider: @escaping @Sendable (UUID) throws -> String?,
                runner: DirectSSHRunner) {
        self.machineProvider = machineProvider
        self.passwordProvider = passwordProvider
        self.runner = runner
    }

    /// 执行一次已批准的操作。
    public func perform(_ action: ApprovedDirectAction) async throws -> DirectActionResult {
        guard let machine = machineProvider(action.machineID),
              machine.id == action.machineID else {
            throw DirectToolError.machineRemoved
        }
        if action.tool == "system_keep_awake" {
            throw DirectToolError.unsupportedTool(action.tool)
        }
        let password: String?
        if machine.usesPassword {
            let stored = try passwordProvider(machine.id)
            guard let stored, !stored.isEmpty else {
                throw DirectToolError.passwordMissing(machine.name)
            }
            password = stored
        } else {
            password = nil
        }
        let arguments = try Self.parseArguments(action.argumentsData)
        let platform = try await platformCache.platform(for: machine, password: password,
                                                        runner: runner)
        let result: [String: Any]
        switch action.tool {
        case "exec":
            result = try await exec(arguments, machine: machine, password: password)
        case "file_read":
            result = try await fileRead(arguments, machine: machine, password: password)
        case "file_write":
            result = try await fileWrite(arguments, machine: machine, password: password)
        case "file_edit":
            result = try await fileEdit(arguments, machine: machine, password: password)
        case "file_list":
            result = try await fileList(arguments, machine: machine, password: password,
                                        platform: platform)
        case "file_stat":
            result = try await fileStat(arguments, machine: machine, password: password,
                                        platform: platform)
        case "file_delete":
            result = try await fileDelete(arguments, machine: machine, password: password)
        case "process_list":
            result = try await processList(machine: machine, password: password,
                                           platform: platform)
        case "process_kill":
            result = try await processKill(arguments, machine: machine, password: password)
        case "system_info":
            result = try await systemInfo(machine: machine, password: password,
                                          platform: platform)
        default:
            throw DirectToolError.invalidArguments("未知工具: \(action.tool)")
        }
        return DirectActionResult(json: try Self.encode(result))
    }

    // MARK: - exec

    private func exec(_ arguments: [String: Any],
                      machine: DirectMachine,
                      password: String?) async throws -> [String: Any] {
        guard let command = arguments["command"] as? String, !command.isEmpty else {
            throw DirectToolError.invalidArguments("command 必填")
        }
        let args = (arguments["args"] as? [String]) ?? []
        var pieces: [String] = []
        if let cwd = Self.nonEmpty(arguments["cwd"] as? String) {
            pieces.append("cd " + POSIXShell.quote(cwd))
        }
        var envPrefix = ""
        if let env = arguments["env"] as? [String: String], !env.isEmpty {
            let assignments = env.keys.sorted().map { key in
                POSIXShell.quote(key) + "=" + POSIXShell.quote(env[key] ?? "")
            }
            envPrefix = "env " + assignments.joined(separator: " ") + " "
        }
        var cmdline = envPrefix + command
        if !args.isEmpty {
            cmdline += " " + args.map(POSIXShell.quote).joined(separator: " ")
        }
        pieces.append(cmdline)
        let script = pieces.joined(separator: " && ")
        let timeoutMs = Self.intValue(arguments["timeoutMs"])
        // 默认 30 分钟，低于审批通道 1 小时的接收上限，避免“远端已执行但回包被判失败”。
        let timeout: Duration = timeoutMs.map { .milliseconds($0) } ?? .seconds(1800)

        let result = try await runner.run(machine: machine, password: password,
                                          script: script, timeout: timeout,
                                          maxCollectedBytes: 16 << 20)
        if result.timedOut {
            let detail = timeoutMs.map { "exec 超时（\($0) ms）" } ?? "exec 超时（默认 30 分钟）"
            throw DirectToolError.timeout(detail + "，本地连接已终止")
        }
        try Self.throwIfConnectionFailure(result)
        return [
            "exitCode": Int(result.exitCode),
            "truncated": result.truncated,
            "stdout": String(decoding: result.stdout, as: UTF8.self),
            "stderr": String(decoding: result.stderr, as: UTF8.self),
        ]
    }

    // MARK: - 文件

    private func fileRead(_ arguments: [String: Any],
                          machine: DirectMachine,
                          password: String?) async throws -> [String: Any] {
        guard let path = Self.nonEmpty(arguments["path"] as? String) else {
            throw DirectToolError.invalidArguments("path 必填")
        }
        let offset = Self.intValue(arguments["offset"]) ?? 0
        guard offset >= 0, offset < Int64.max else {
            throw DirectToolError.invalidArguments("offset 超出范围")
        }
        var limit = Self.intValue(arguments["limit"]) ?? 262_144
        if limit <= 0 { limit = 262_144 }
        limit = min(limit, 32 << 20)

        let p = POSIXShell.quote(path)
        let script = """
        p=\(p)
        if [ -f "$p" ]; then :; elif [ -d "$p" ]; then echo __ADA_ERR__isdir; exit 4; \
        else echo __ADA_ERR__notfound; exit 3; fi
        size=$(wc -c < "$p" | tr -d ' ') || exit 5
        printf '__ADA_SIZE__%s\\n' "$size"
        tail -c +\(offset + 1) "$p" | head -c \(limit) | base64
        """
        let result = try await runner.run(machine: machine, password: password,
                                          script: script, timeout: .seconds(60))
        try Self.throwIfConnectionFailure(result)
        try Self.throwIfMarker(result, path: path)

        let text = String(decoding: result.stdout, as: UTF8.self)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first, first.hasPrefix("__ADA_SIZE__"),
              let totalSize = Int64(first.dropFirst("__ADA_SIZE__".count)
                .trimmingCharacters(in: .whitespaces)) else {
            throw DirectToolError.remote("读取文件失败：无法解析大小")
        }
        let base64 = lines.dropFirst().joined()
        let decoded = Data(base64Encoded: base64,
                           options: .ignoreUnknownCharacters) ?? Data()
        let eof: Bool
        let (end, endOverflow) = offset.addingReportingOverflow(Int64(decoded.count))
        if endOverflow {
            eof = true
        } else {
            eof = end >= totalSize
        }
        return [
            "data": decoded.base64EncodedString(),
            "totalSize": totalSize,
            "eof": eof,
        ]
    }

    private func fileWrite(_ arguments: [String: Any],
                           machine: DirectMachine,
                           password: String?) async throws -> [String: Any] {
        guard let path = Self.nonEmpty(arguments["path"] as? String) else {
            throw DirectToolError.invalidArguments("path 必填")
        }
        guard let dataString = arguments["data"] as? String else {
            throw DirectToolError.invalidArguments("data 必填")
        }
        guard let data = Data(base64Encoded: dataString) else {
            throw DirectToolError.invalidArguments("data 非合法 base64")
        }
        let mode = Self.intValue(arguments["mode"]) ?? 420
        let octal = String(mode, radix: 8)
        let p = POSIXShell.quote(path)
        let script = """
        p=\(p)
        d=$(dirname -- "$p")
        [ -d "$d" ] || { echo __ADA_ERR__nodir; exit 4; }
        existed=0
        if [ -e "$p" ]; then [ -f "$p" ] || { echo __ADA_ERR__notfile; exit 5; }; existed=1; fi
        cat > "$p" || exit 6
        if [ "$existed" = 0 ]; then chmod \(octal) "$p" || exit 7; fi
        """
        let result = try await runner.run(machine: machine, password: password,
                                          script: script, stdin: data,
                                          timeout: .seconds(60))
        try Self.throwIfConnectionFailure(result)
        if Self.marker(result) == "__ADA_ERR__nodir" {
            throw DirectToolError.invalidArguments("目标目录不存在: \(path)")
        }
        if result.exitCode != 0 {
            throw DirectToolError.remote("写入失败（退出码 \(result.exitCode)）")
        }
        return ["written": data.count]
    }

    private func fileEdit(_ arguments: [String: Any],
                          machine: DirectMachine,
                          password: String?) async throws -> [String: Any] {
        guard let path = Self.nonEmpty(arguments["path"] as? String),
              let oldText = arguments["oldText"] as? String, !oldText.isEmpty,
              let newText = arguments["newText"] as? String else {
            throw DirectToolError.invalidArguments("path/oldText/newText 必填")
        }
        let p = POSIXShell.quote(path)
        let checkScript = """
        p=\(p)
        if [ -f "$p" ]; then :; elif [ -d "$p" ]; then echo __ADA_ERR__isdir; exit 4; \
        else echo __ADA_ERR__notfound; exit 3; fi
        wc -c < "$p" | tr -d ' '
        """
        let check = try await runner.run(machine: machine, password: password,
                                         script: checkScript, timeout: .seconds(30))
        try Self.throwIfConnectionFailure(check)
        try Self.throwIfMarker(check, path: path)
        guard let size = Int64(String(decoding: check.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw DirectToolError.remote("读取文件大小失败")
        }
        if size > 32 << 20 {
            throw DirectToolError.invalidArguments(
                "文件过大（\(size) 字节，上限 \(32 << 20)），file_edit 需整文件读入")
        }
        let read = try await runner.run(machine: machine, password: password,
                                        script: "cat -- \(p)", timeout: .seconds(60))
        try Self.throwIfConnectionFailure(read)
        let content = read.stdout
        let needle = Data(oldText.utf8)
        let replacement = Data(newText.utf8)
        let matches = Self.countOccurrences(of: needle, in: content)
        guard matches == 1 else {
            let detail = matches == 0
                ? "oldText 未在文件中出现（-32002：需唯一匹配）"
                : "oldText 出现 \(matches) 次，必须唯一"
            throw DirectToolError.invalidArguments(detail)
        }
        var updated = Data()
        if let range = content.range(of: needle) {
            updated.append(content[content.startIndex..<range.lowerBound])
            updated.append(replacement)
            updated.append(content[range.upperBound...])
        }
        let write = try await runner.run(machine: machine, password: password,
                                         script: "cat > \(p)", stdin: updated,
                                         timeout: .seconds(60))
        try Self.throwIfConnectionFailure(write)
        if write.exitCode != 0 {
            throw DirectToolError.remote("写回失败（退出码 \(write.exitCode)）")
        }
        return ["replaced": 1]
    }

    private func fileList(_ arguments: [String: Any],
                          machine: DirectMachine,
                          password: String?,
                          platform: DirectPlatform) async throws -> [String: Any] {
        guard let path = Self.nonEmpty(arguments["path"] as? String) else {
            throw DirectToolError.invalidArguments("path 必填")
        }
        let p = POSIXShell.quote(path)
        let statCommand = platform == .linux
            ? "stat -c '%s\\t%Y\\t%F\\t%n'"
            : "stat -f '%z\\t%m\\t%HT\\t%N'"
        let script = """
        p=\(p)
        [ -d "$p" ] || { echo __ADA_ERR__notfound; exit 3; }
        cd "$p" || exit 4
        LC_ALL=C find . -mindepth 1 -maxdepth 1 -exec \(statCommand) {} +
        """
        let result = try await runner.run(machine: machine, password: password,
                                          script: script, timeout: .seconds(30))
        try Self.throwIfConnectionFailure(result)
        try Self.throwIfMarker(result, path: path)
        if result.exitCode != 0 {
            throw DirectToolError.remote("列目录失败（退出码 \(result.exitCode)）")
        }

        let text = String(decoding: result.stdout, as: UTF8.self)
        var entries: [[String: Any]] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = rawLine.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 4 else {
                throw DirectToolError.invalidArguments(
                    "目录项名称无法无歧义解析（可能含制表符或换行），已拒绝列出以免误操作")
            }
            var name = String(fields[3])
            if name.hasPrefix("./") { name.removeFirst(2) }
            if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
                name.removeFirst()
                name.removeLast()
            }
            guard let size = Int64(fields[0]),
                  let epoch = Double(fields[1]) else {
                throw DirectToolError.remote("目录项格式无法识别")
            }
            let type = String(fields[2]).lowercased()
            entries.append([
                "name": name,
                "size": size,
                "isDir": type.contains("directory"),
                "modTime": Self.rfc3339(epoch: epoch),
            ])
        }
        entries.sort { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
        return ["entries": entries]
    }

    private func fileStat(_ arguments: [String: Any],
                          machine: DirectMachine,
                          password: String?,
                          platform: DirectPlatform) async throws -> [String: Any] {
        guard let path = Self.nonEmpty(arguments["path"] as? String) else {
            throw DirectToolError.invalidArguments("path 必填")
        }
        let statCommand = platform == .linux
            ? "stat -L -c '%s\\t%F\\t%Y\\t%a' -- \"$p\""
            : "stat -L -f '%z\\t%HT\\t%m\\t%Lp' \"$p\""
        let script = """
        p=\(POSIXShell.quote(path))
        \(statCommand)
        """
        let result = try await runner.run(machine: machine, password: password,
                                          script: script, timeout: .seconds(30))
        try Self.throwIfConnectionFailure(result)
        if result.exitCode != 0 {
            throw DirectToolError.notFound(path)
        }
        let fields = String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 4,
              let size = Int64(fields[0]),
              let epoch = Double(fields[2]) else {
            throw DirectToolError.remote("stat 输出无法识别")
        }
        let type = String(fields[1]).lowercased()
        let isDir = type.contains("directory")
        let octal = String(fields[3])
        return [
            "size": size,
            "isDir": isDir,
            "modTime": Self.rfc3339(epoch: epoch),
            "mode": Self.goMode(isDir: isDir, octal: octal),
        ]
    }

    private func fileDelete(_ arguments: [String: Any],
                            machine: DirectMachine,
                            password: String?) async throws -> [String: Any] {
        guard let path = Self.nonEmpty(arguments["path"] as? String) else {
            throw DirectToolError.invalidArguments("path 必填")
        }
        let p = POSIXShell.quote(path)
        let script = """
        p=\(p)
        if [ -L "$p" ]; then rm -f "$p" || exit 6
        elif [ -d "$p" ]; then rmdir "$p" 2>/dev/null || { echo __ADA_ERR__notempty; exit 7; }
        elif [ -e "$p" ]; then rm -f "$p" || exit 6
        else echo __ADA_ERR__notfound; exit 3; fi
        """
        let result = try await runner.run(machine: machine, password: password,
                                          script: script, timeout: .seconds(30))
        try Self.throwIfConnectionFailure(result)
        if Self.marker(result) == "__ADA_ERR__notempty" {
            throw DirectToolError.directoryNotEmpty(path)
        }
        try Self.throwIfMarker(result, path: path)
        if result.exitCode != 0 {
            throw DirectToolError.remote("删除失败（退出码 \(result.exitCode)）")
        }
        return ["deleted": true]
    }

    // MARK: - 进程与系统

    private func processList(machine: DirectMachine,
                             password: String?,
                             platform: DirectPlatform) async throws -> [String: Any] {
        let script = platform == .linux
            ? "LC_ALL=C ps -eo pid=,comm=,pcpu=,rss="
            : "LC_ALL=C ps -axo pid=,ucomm=,pcpu=,rss="
        let result = try await runner.run(machine: machine, password: password,
                                          script: script, timeout: .seconds(30))
        try Self.throwIfConnectionFailure(result)
        if result.exitCode != 0 {
            throw DirectToolError.remote("采集进程失败（退出码 \(result.exitCode)）")
        }
        let text = String(decoding: result.stdout, as: UTF8.self)
        var processes: [[String: Any]] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 4,
                  let pid = Int(fields[0]), pid > 0,
                  let cpu = Double(fields[fields.count - 2]),
                  let rss = Int64(fields[fields.count - 1]), rss >= 0 else { continue }
            let (memBytes, memOverflow) = rss.multipliedReportingOverflow(by: 1024)
            guard !memOverflow else { continue }
            let name = fields[1..<(fields.count - 2)].map(String.init).joined(separator: " ")
            guard !name.isEmpty else { continue }
            processes.append([
                "pid": pid,
                "name": name,
                "cpu": cpu,
                "memBytes": memBytes,
            ])
        }
        return ["processes": processes]
    }

    private func processKill(_ arguments: [String: Any],
                             machine: DirectMachine,
                             password: String?) async throws -> [String: Any] {
        guard let pid = Self.intValue(arguments["pid"]), pid > 0 else {
            throw DirectToolError.invalidArguments("pid 必填且为正")
        }
        let script = """
        kill -0 \(pid) 2>/dev/null || { echo __ADA_ERR__notfound; exit 3; }
        kill \(pid) || exit 6
        """
        let result = try await runner.run(machine: machine, password: password,
                                          script: script, timeout: .seconds(30))
        try Self.throwIfConnectionFailure(result)
        if Self.marker(result) == "__ADA_ERR__notfound" {
            throw DirectToolError.notFound("进程 \(pid)")
        }
        if result.exitCode != 0 {
            throw DirectToolError.remote("结束进程失败（退出码 \(result.exitCode)）")
        }
        return ["killed": true]
    }

    private func systemInfo(machine: DirectMachine,
                            password: String?,
                            platform: DirectPlatform) async throws -> [String: Any] {
        let script: String
        switch platform {
        case .linux:
            script = """
            printf 'os=linux\\narch=%s\\nhostname=%s\\n' "$(uname -m)" "$(hostname)"
            printf 'load=%s\\n' "$(cut -d' ' -f1-3 /proc/loadavg)"
            printf 'uptime=%s\\n' "$(cut -d' ' -f1 /proc/uptime)"
            """
        case .darwin:
            script = """
            printf 'os=darwin\\narch=%s\\nhostname=%s\\n' "$(uname -m)" "$(hostname)"
            printf 'load=%s\\n' "$(sysctl -n vm.loadavg | tr -d '{}')"
            printf 'uptime=%s\\n' "$(( $(date +%s) - $(sysctl -n kern.boottime | sed -n 's/.*sec = \\([0-9]*\\).*/\\1/p') ))"
            """
        }
        let result = try await runner.run(machine: machine, password: password,
                                          script: script, timeout: .seconds(30))
        try Self.throwIfConnectionFailure(result)
        if result.exitCode != 0 {
            throw DirectToolError.remote("采集系统信息失败（退出码 \(result.exitCode)）")
        }
        var values: [String: String] = [:]
        for line in String(decoding: result.stdout, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            values[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        guard let os = values["os"], let arch = values["arch"],
              let hostname = values["hostname"], let load = values["load"],
              let uptimeText = values["uptime"], let uptime = UInt64(uptimeText) else {
            throw DirectToolError.remote("系统信息输出无法识别")
        }
        let loads = load.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .compactMap { Double($0) }
        return [
            "os": os,
            "arch": arch,
            "hostname": hostname,
            "loadAvg": loads,
            "uptimeSec": uptime,
        ]
    }

    // MARK: - 解析与错误

    static func throwIfConnectionFailure(_ result: SSHProcessResult) throws {
        // ssh 传输/认证失败固定以 255 退出；远端命令自身可用非 255 退出并写
        // 任意 stderr（例如 permission denied），不能把后者误判为连接失败。
        guard result.exitCode == 255 else { return }
        let text = String(decoding: result.stderr, as: UTF8.self).lowercased()
        let markers = ["host key verification failed", "permission denied",
                       "authentication failed", "connection refused",
                       "could not resolve hostname", "connection timed out",
                       "no route to host", "broken pipe", "connection reset"]
        guard markers.contains(where: { text.contains($0) }) else { return }
        let masked = SecretMasker.mask(String(decoding: result.stderr, as: UTF8.self))
        throw DirectToolError.connection("SSH 连接失败：" + String(masked.prefix(600)))
    }

    private static func marker(_ result: SSHProcessResult) -> String? {
        String(decoding: result.stdout, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .first { $0.hasPrefix("__ADA_ERR__") }
            .map(String.init)
    }

    private static func throwIfMarker(_ result: SSHProcessResult, path: String) throws {
        switch marker(result) {
        case "__ADA_ERR__notfound": throw DirectToolError.notFound(path)
        case "__ADA_ERR__isdir": throw DirectToolError.invalidArguments("path 是目录: \(path)")
        case "__ADA_ERR__notfile": throw DirectToolError.notRegular(path)
        case "__ADA_ERR__nodir":
            throw DirectToolError.invalidArguments("目标目录不存在: \(path)")
        case "__ADA_ERR__notempty": throw DirectToolError.directoryNotEmpty(path)
        default: return
        }
    }

    private static func parseArguments(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            throw DirectToolError.invalidArguments("工具参数必须是 JSON 对象")
        }
        return dictionary
    }

    private static func encode(_ object: [String: Any]) throws -> Data {
        do {
            return try JSONSerialization.data(withJSONObject: object)
        } catch {
            throw DirectToolError.remote("结果序列化失败：\(error.localizedDescription)")
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ value: Any?) -> Int64? {
        (value as? NSNumber)?.int64Value
    }

    private static func countOccurrences(of needle: Data, in haystack: Data) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let range = haystack.range(of: needle, in: searchRange) {
            count += 1
            searchRange = range.upperBound..<haystack.endIndex
        }
        return count
    }

    private static func rfc3339(epoch: Double) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: Date(timeIntervalSince1970: epoch))
    }

    /// 与 Go `fs.FileMode.String()` 一致的 mode 渲染（类型字符 + setuid/setgid/sticky + rwx）。
    static func goMode(isDir: Bool, octal: String) -> String {
        let value = Int(octal, radix: 8) ?? 0
        var type = ""
        if isDir { type += "d" }
        if value & 0o4000 != 0 { type += "u" }
        if value & 0o2000 != 0 { type += "g" }
        if value & 0o1000 != 0 { type += "t" }
        if type.isEmpty { type = "-" }
        let rwx = Array("rwxrwxrwx")
        for index in 0..<9 {
            type.append(value & (0o400 >> index) != 0 ? rwx[index] : "-")
        }
        return type
    }
}

extension ApprovedDirectActionService: DirectActionExecuting {
    /// 审批通道使用的执行入口：只把 JSON 结果交给服务端回传。
    public func execute(_ action: ApprovedDirectAction) async throws -> Data {
        try await perform(action).json
    }
}
