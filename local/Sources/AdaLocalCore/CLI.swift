import Foundation
import AdaProtocol

public enum CLICommand: Equatable {
    case machines
    case status
    case forwardList
    case forwardAdd(ForwardConfig)
    case forwardRemove(UInt16)
    case tokenList
    case tokenAdd(String)
    case tokenRemove(Int)
}

public enum CLIError: Error, Equatable {
    case usage
    case daemon(String)
}

public enum CLI {
    public static func parse(_ args: [String]) throws -> CLICommand {
        guard let first = args.first else { throw CLIError.usage }
        switch first {
        case "machines":
            return .machines
        case "status":
            return .status
        case "forward":
            guard args.count >= 2 else { throw CLIError.usage }
            switch args[1] {
            case "list":
                return .forwardList
            case "add":
                guard args.count == 4 else { throw CLIError.usage }
                return .forwardAdd(try ForwardSpec.parse(localPort: args[2], target: args[3]))
            case "remove":
                guard args.count == 3, let port = UInt16(args[2]), port > 0 else { throw CLIError.usage }
                return .forwardRemove(port)
            default:
                throw CLIError.usage
            }
        case "tokens":
            guard args.count >= 2 else { throw CLIError.usage }
            switch args[1] {
            case "list":
                guard args.count == 2 else { throw CLIError.usage }
                return .tokenList
            case "add":
                guard args.count == 3, !args[2].isEmpty else { throw CLIError.usage }
                return .tokenAdd(args[2])
            case "remove":
                guard args.count == 3, let index = Int(args[2]), index > 0 else {
                    throw CLIError.usage
                }
                return .tokenRemove(index)
            default:
                throw CLIError.usage
            }
        default:
            throw CLIError.usage
        }
    }

    public static func run(_ args: [String]) -> Int32 {
        let command: CLICommand
        do { command = try parse(args) }
        catch {
            FileHandle.standardError.write(Data("用法: AdaLocal machines | status | tokens list | tokens add <A-...> | tokens remove <index> | forward add <port> <machine:remotePort> | forward remove <port> | forward list\n".utf8))
            return 2
        }
        // token 命令直接读写本地配置，不依赖 daemon；改完提示重启生效。
        let payload: [String: Any]
        switch command {
        case .tokenList, .tokenAdd, .tokenRemove:
            return LocalTokenCLI.run(command: command)
        case .machines: payload = ["command": "machines"]
        case .status: payload = ["command": "status"]
        case .forwardList: payload = ["command": "forward.list"]
        case .forwardAdd(let cfg):
            payload = ["command": "forward.add", "listenPort": Int(cfg.listenPort),
                       "machine": cfg.machine,
                       "remotePort": Int(HostPort.parse(cfg.dialAddr)?.port ?? 0)]
        case .forwardRemove(let port):
            payload = ["command": "forward.remove", "listenPort": Int(port)]
        }
        let semaphore = DispatchSemaphore(value: 0)
        var exitCode: Int32 = 1
        Task {
            defer { semaphore.signal() }
            do {
                let response = try await CLIClient.request(payload)
                if !response.ok {
                    FileHandle.standardError.write(Data(((response.error ?? "请求失败") + "\n").utf8))
                    exitCode = 1
                    return
                }
                print(try format(response.data))
                exitCode = 0
            } catch {
                FileHandle.standardError.write(Data(("daemon 连接失败: \(error)\n").utf8))
                exitCode = 2
            }
        }
        semaphore.wait()
        return exitCode
    }

    private static func format(_ data: Any?) throws -> String {
        guard let rows = data as? [[String: Any]] else {
            if let object = data as? [String: Any] {
                return object.map { "\($0.key): \($0.value)" }.sorted().joined(separator: "\n")
            }
            return data.map { "\($0)" } ?? ""
        }
        return rows.map { row in
            row.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        }.joined(separator: "\n")
    }
}

/// 被控端 token 的本地 CLI：直接读写 `LocalPaths.configURL`，不经过 daemon。
/// 所有输出只含序号与固定文案，绝不回显 token 或哈希。
public enum LocalTokenCLI {
    public static func run(command: CLICommand,
                           configURL: URL = LocalPaths.configURL,
                           output: (String) -> Void = { print($0) },
                           errorOutput: (String) -> Void = { message in
                               FileHandle.standardError.write(Data((message + "\n").utf8))
                           }) -> Int32 {
        do {
            var config = try LocalConfigStore.load(from: configURL)
            switch command {
            case .tokenList:
                if config.machineTokens.isEmpty {
                    output("尚未导入被控端 token。")
                } else {
                    output("被控端 token（共 \(config.machineTokens.count) 个）：")
                    for index in config.machineTokens.indices {
                        output("\(index + 1). 已导入（不显示内容）")
                    }
                }
            case .tokenAdd(let raw):
                let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard MachineTokenScope.isValidToken(token) else {
                    errorOutput("token 无效：应以 A- 开头且长度至少 16 个字符")
                    return 1
                }
                let existingHashes = Set(MachineTokenScope.hashes(config.machineTokens))
                guard !existingHashes.contains(MachineTokenScope.hash(token)) else {
                    errorOutput("该 token 已导入")
                    return 1
                }
                guard config.machineTokens.count < MachineTokenScope.maxTokens else {
                    errorOutput("被控端 token 数量已达上限 \(MachineTokenScope.maxTokens) 个")
                    return 1
                }
                config.machineTokens.append(token)
                try LocalConfigStore.validate(config, url: configURL)
                try LocalConfigStore.save(config, to: configURL)
                output("已添加被控端 token（共 \(config.machineTokens.count) 个）。重启 daemon 后生效。")
            case .tokenRemove(let index):
                guard index >= 1, index <= config.machineTokens.count else {
                    let range = config.machineTokens.isEmpty
                        ? "当前没有可移除的 token"
                        : "有效范围 1-\(config.machineTokens.count)"
                    errorOutput("索引超出范围：\(range)")
                    return 1
                }
                config.machineTokens.remove(at: index - 1)
                try LocalConfigStore.validate(config, url: configURL)
                try LocalConfigStore.save(config, to: configURL)
                output("已移除被控端 token（剩余 \(config.machineTokens.count) 个）。重启 daemon 后生效。")
            default:
                errorOutput("不支持的 token 命令")
                return 2
            }
            return 0
        } catch let error as LocalConfigError {
            errorOutput(error.message)
            return 1
        } catch {
            errorOutput("操作失败：\(error.localizedDescription)")
            return 1
        }
    }
}
