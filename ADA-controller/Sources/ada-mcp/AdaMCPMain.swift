// AdaMCPMain.swift
// ada-mcp helper 可执行文件入口。
//
// 职责：随 App 分发（Contents/Helpers/ada-mcp）的 stdio MCP server。
// claude 以 `ada-mcp --config <path>` 启动本进程：
//   1. 读取 App 在启动 claude 前写入的 helper 配置（relayURL / clientToken / machines）；
//   2. 建立一条独立于 App 监控连接的 relay client 连接，MachineRouter 按
//      tools/call 参数里的 machine 路由到对应被控机器的 exec 通道；
//   3. MCPServer 从 stdin 读 NDJSON 请求，把 11 个远程工具的应答写回 stdout。
//
// 契约（设计文档 §6.6）：
// - stdout 是 MCP 协议专用通道：只允许 MCPServer 写 NDJSON，其他输出一律 stderr；
// - `--config` 缺失或配置非法 → stderr 说明原因，退出码 2；
// - 运行期意外失败 → stderr，退出码 1；
// - stdin EOF（claude 退出/关闭管道）→ 依次关闭 router 与 relay，退出码 0；
// - 任何日志/错误都不得包含 clientToken。

import Darwin
import Foundation
import AdaControllerCore

@main
struct AdaMCPMain {
    static func main() async {
        // 1. 参数解析：只接受 `--config <path>` 形式。
        guard let configPath = configPath(from: Array(CommandLine.arguments.dropFirst())) else {
            writeStderr("ada-mcp：缺少 --config <path> 参数。用法：ada-mcp --config <path>")
            exit(2)
        }

        // 2. 配置加载：缺失/不可读/JSON 或字段非法统一按「配置错误」退出 2。
        let config: MCPHelperConfig
        do {
            config = try MCPHelperConfig.load(from: URL(fileURLWithPath: configPath))
        } catch {
            writeStderr("ada-mcp：配置加载失败：\(message(for: error))")
            exit(2)
        }

        // 3. 运行主循环；配置问题之外的一切失败按运行期错误退出 1。
        do {
            try await run(config)
        } catch {
            writeStderr("ada-mcp：运行期错误：\(message(for: error))")
            exit(1)
        }
        exit(0)
    }

    /// helper 主循环：按配置装配 relay/直连路由与 MCP server，阻塞到 stdin EOF。
    private static func run(_ config: MCPHelperConfig) async throws {
        // relay 只在存在 relay 机器时建立；纯直连会话不触达 relay。
        var relay: RelayConnection?
        var relayRouter: MachineRouter?
        var relayTask: Task<Void, Never>?
        if !config.machines.isEmpty {
            guard let relayURL = URL(string: config.relayURL) else {
                throw RuntimeError.invalidRelayURL(config.relayURL)
            }
            let connection = RelayConnection(relayURL: relayURL, token: config.clientToken,
                                             clientType: "helper",
                                             machineTokenHashes: config.machineTokenHashes)
            relay = connection
            relayTask = Task { await connection.run() }
            relayRouter = MachineRouter(relay: connection, idleTimeout: .seconds(600))
        }

        // 直连机器只能经本机审批通道向 App 申请，helper 不持有任何凭据。
        var directProxy: DirectActionProxy?
        if !config.directMachines.isEmpty, let socket = config.approvalSocket {
            directProxy = DirectActionProxy(socketPath: socket,
                                            machines: config.directMachines)
        }
        let directNames = Set(config.directMachines.map(\.name))
        // 远程工具逐次确认（Hermes 会话）：中继调用先经本机审批通道获批才执行。
        let relayRoute: (any MachineRouting)?
        if let relayRouter, config.requireRelayApproval, let socket = config.approvalSocket {
            relayRoute = RelayApprovalRouter(socketPath: socket, relay: relayRouter)
        } else {
            relayRoute = relayRouter
        }
        let router = CompositeMachineRouter(relay: relayRoute,
                                            direct: directProxy,
                                            directNames: directNames)

        let allowed = Set(config.machines).union(directNames)
        var machineAliases: [String: [String]] = [:]
        for machine in config.directMachines {
            if let host = machine.host, !host.isEmpty {
                machineAliases[machine.name, default: []].append(host)
            }
        }
        for (machine, alias) in config.machineAliases {
            machineAliases[machine, default: []].append(alias)
        }
        let server = MCPServer(router: router,
                               allowedMachines: allowed,
                               machineAliases: machineAliases,
                               write: { data in
            // stdout 只允许写 MCP 应答（NDJSON）。写失败向上抛给 MCPServer，
            // 不在本闭包里打印任何内容，避免污染协议通道。
            try FileHandle.standardOutput.write(contentsOf: data)
        })

        // 行泵把阻塞 readLine 放到专用队列；MCPServer 每收到一行（一个
        // JSON-RPC 请求）就立即处理，绝不会缓冲到 EOF 才响应。
        let stdin = StdinLinePump()
        await server.run(readLine: { await stdin.nextLine() })

        // stdin EOF/读错误：与 claude 的管道已断开，按依赖顺序回收资源
        // （先关闭各机器会话，再停止 relay），随后由 main 以 0 退出。
        await router.shutdown()
        await relay?.stop()
        relayTask?.cancel()
    }

    /// 解析 `--config <path>`，返回其后的路径；缺少参数或没有取值时返回 nil。
    private static func configPath(from arguments: [String]) -> String? {
        guard let optionIndex = arguments.firstIndex(of: "--config") else { return nil }
        let valueIndex = arguments.index(after: optionIndex)
        guard valueIndex < arguments.endIndex else { return nil }
        let path = arguments[valueIndex]
        return path.isEmpty ? nil : path
    }

    /// 错误 → 可读消息；MCPHelperConfigError 自带中文 errorDescription。
    private static func message(for error: Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription {
            return description
        }
        return String(describing: error)
    }

    /// 运行期意外错误（配置已通过校验，这些情况理论不可达）。
    private enum RuntimeError: LocalizedError {
        case invalidRelayURL(String)
        var errorDescription: String? {
            switch self {
            case .invalidRelayURL(let url):
                return "relayURL 无法解析：\(url)"
            }
        }
    }
}

/// stderr 诊断输出（stdout 被 MCP 协议独占，任何提示都不得写那里）。
private func writeStderr(_ message: String) {
    let line = message.hasSuffix("\n") ? message : message + "\n"
    FileHandle.standardError.write(Data(line.utf8))
}

/// stdin 行泵：把阻塞的 `readLine` 调度到专用串行队列，逐行交付给 MCPServer。
///
/// 为什么不一次性读完 stdin：MCPServer 是逐行处理的交互式协议，claude
/// 每写一行就期待应答；缓冲到 EOF 会让整个会话期间都收不到响应。
///
/// 为什么用「串行队列 + continuation」而不是多个 Task 推入 actor 队列：
/// `readLine` 会阻塞到下一行可用；串行队列保证（1）不占用主线程与 Swift
/// 并发协作线程池，（2）上一行被消费后才读取下一行，天然保序——从多个
/// Task 并发推入 actor 队列无法保证跨任务的行序。`strippingNewline: false`
/// 保留原始行字节（含换行），MCPServer 的 JSON 解析接受尾随空白；EOF 返回
/// nil，MCPServer 据此结束读循环。MCPServer 顺序调用 nextLine()，因此任意
/// 时刻至多有一个阻塞读取在途。
private final class StdinLinePump: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ada-vinci.ada-mcp.stdin",
                                      qos: .userInitiated)
    /// 跨读取调用保留的未成行字节（一次 read 可能含多行或半行）。
    private var pending = Data()

    /// 读取下一行（保留行尾换行）；stdin EOF 时返回 nil。
    /// 单行超过 NDJSONLimits.maxLineBytes 时返回 nil（fail closed，结束 helper）。
    func nextLine() async -> Data? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: readBoundedLine())
            }
        }
    }

    private func readBoundedLine() -> Data? {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            if let newline = pending.firstIndex(of: 0x0A) {
                let end = pending.index(after: newline)
                let length = pending.distance(from: pending.startIndex, to: end)
                guard length <= NDJSONLimits.maxLineBytes else { return nil }
                let line = Data(pending[..<end])
                pending.removeSubrange(..<end)
                return line
            }
            if pending.count > NDJSONLimits.maxLineBytes { return nil }
            let count = read(STDIN_FILENO, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                return pending.isEmpty ? nil : Data(pending)
            }
            if count == 0 {
                guard !pending.isEmpty else { return nil }
                let line = Data(pending)
                pending.removeAll()
                return line
            }
            pending.append(contentsOf: chunk[0..<count])
        }
    }
}
