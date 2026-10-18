import Foundation

public enum CLICommand: Equatable {
    case machines
    case status
    case forwardList
    case forwardAdd(ForwardConfig)
    case forwardRemove(UInt16)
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
        default:
            throw CLIError.usage
        }
    }

    public static func run(_ args: [String]) -> Int32 {
        let command: CLICommand
        do { command = try parse(args) }
        catch {
            FileHandle.standardError.write(Data("用法: AdaLocal machines | status | forward add <port> <machine:remotePort> | forward remove <port> | forward list\n".utf8))
            return 2
        }
        let semaphore = DispatchSemaphore(value: 0)
        var exitCode: Int32 = 1
        Task {
            defer { semaphore.signal() }
            do {
                let payload: [String: Any]
                switch command {
                case .machines: payload = ["command": "machines"]
                case .status: payload = ["command": "status"]
                case .forwardList: payload = ["command": "forward.list"]
                case .forwardAdd(let cfg):
                    let parts = cfg.dialAddr.split(separator: ":")
                    payload = ["command": "forward.add", "listenPort": Int(cfg.listenPort),
                               "machine": cfg.machine, "remotePort": Int(parts.last ?? "0") ?? 0]
                case .forwardRemove(let port):
                    payload = ["command": "forward.remove", "listenPort": Int(port)]
                }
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
