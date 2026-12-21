// MCPConfigBuilder.swift
// 生成 claude CLI 所需的 MCP 配置文件与 ada-mcp helper 配置文件。
//
// 职责：
// - mcpConfig(helperPath:helperConfigPath:)：生成 `--mcp-config` 指向的 JSON，
//   固定只声明一个 stdio MCP server「ada」，command 为随包 helper 可执行文件，
//   args 为 ["--config", <helper 配置文件路径>]；配合 `--strict-mcp-config`
//   隔离用户既有的 MCP 配置（设计文档 §6.6）。
// - helperConfig(relayURL:clientToken:machines:)：生成 helper 启动配置，
//   键名与 helper 侧的 MCPHelperConfig 完全一致（relayURL/clientToken/machines）。
// - writeMCPConfig / writeHelperConfig：父目录 0700、原子写入、文件 0600。
//
// 安全约定（设计文档 §6.8）：
// - helper 配置含 client token，只写入 0600 文件，绝不进入日志或错误消息；
// - 空白 helper 路径/配置路径/token 一律拒绝（中文错误），避免生成坏配置。

import Foundation

/// MCP 配置生成的错误类型。
public enum MCPConfigBuilderError: Error, Equatable, Sendable {
    /// helper 可执行文件路径为空。
    case emptyHelperPath
    /// helper 配置文件路径为空。
    case emptyHelperConfigPath
    /// relay client token 为空（错误消息中不回显其值）。
    case emptyClientToken
    /// 文件系统写入失败（消息为中文，只含路径与底层原因）。
    case io(String)
}

extension MCPConfigBuilderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .emptyHelperPath:
            return "helperPath 不能为空：请提供 ada-mcp helper 可执行文件路径"
        case .emptyHelperConfigPath:
            return "helperConfigPath 不能为空：请提供 helper 配置文件（--config 参数）的路径"
        case .emptyClientToken:
            return "clientToken 不能为空：请先在设置中填写 relay client token"
        case .io(let message):
            return message
        }
    }
}

/// 生成与写入 claude CLI 的 MCP 配置和 ada-mcp helper 配置。
public enum MCPConfigBuilder {

    /// `--mcp-config` 文件的 JSON 内容：只含一个 stdio server「ada」。
    ///
    /// 输出形如
    /// `{"mcpServers":{"ada":{"command":"<helperPath>","args":["--config","<helperConfigPath>"]}}}`。
    public static func mcpConfig(helperPath: String, helperConfigPath: String) throws -> Data {
        let path = helperPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { throw MCPConfigBuilderError.emptyHelperPath }
        let configPath = helperConfigPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !configPath.isEmpty else { throw MCPConfigBuilderError.emptyHelperConfigPath }
        let payload = MCPConfigPayload(mcpServers: [
            "ada": MCPServerPayload(command: path, args: ["--config", configPath]),
        ])
        return try encode(payload)
    }

    /// 写入 `--mcp-config` 文件：父目录 0700、原子写入、文件 0600。
    public static func writeMCPConfig(to url: URL,
                                      helperPath: String,
                                      helperConfigPath: String) throws {
        let data = try mcpConfig(helperPath: helperPath,
                                 helperConfigPath: helperConfigPath)
        try write(data, to: url)
    }

    /// 本机会话的 `--mcp-config` 内容：声明零个 MCP server。
    ///
    /// 与 `--strict-mcp-config` 配合时，Claude 不会加载任何用户 MCP，
    /// 也不会启动 ada helper；本机会话因此没有远程工具可用。
    public static func emptyMCPConfig() throws -> Data {
        try encode(MCPConfigPayload(mcpServers: [:]))
    }

    /// 写入空 MCP 配置（本机会话用），权限与普通配置一致。
    public static func writeEmptyMCPConfig(to url: URL) throws {
        try write(try emptyMCPConfig(), to: url)
    }

    /// ada-mcp helper 的启动配置（键名与 MCPHelperConfig 一致）。
    ///
    /// 空机器清单可生成但会拒绝所有远端调用；App 只在绑定会话中启动 helper，
    /// 因此正常流程不会传入空列表。
    public static func helperConfig(relayURL: String,
                                    clientToken: String,
                                    machines: [String],
                                    machineTokenHashes: [String] = [],
                                    directMachines: [HelperDirectMachine] = [],
                                    approvalSocket: String? = nil,
                                    requireRelayApproval: Bool = false,
                                    machineAliases: [String: String] = [:]) throws -> Data {
        let token = clientToken.trimmingCharacters(in: .whitespacesAndNewlines)
        // 纯直连会话允许空 token；其余情况仍要求 relay token（既有契约）。
        let directOnly = machines.isEmpty && !directMachines.isEmpty
        if token.isEmpty, !directOnly {
            throw MCPConfigBuilderError.emptyClientToken
        }
        // 直接复用 helper 侧的解码类型，保证键名与结构永远一致；
        // relayURL/机器名/直连字段的完整校验由 helper 加载时的 MCPHelperConfig.load 负责。
        let payload = MCPHelperConfig(relayURL: relayURL,
                                      clientToken: token,
                                      machines: machines,
                                      machineTokenHashes: machineTokenHashes,
                                      directMachines: directMachines,
                                      approvalSocket: approvalSocket,
                                      requireRelayApproval: requireRelayApproval,
                                      machineAliases: machineAliases)
        return try encode(payload)
    }

    /// 写入 helper 配置文件：父目录 0700、原子写入、文件 0600。
    public static func writeHelperConfig(to url: URL,
                                         relayURL: String,
                                         clientToken: String,
                                         machines: [String],
                                         machineTokenHashes: [String] = [],
                                         directMachines: [HelperDirectMachine] = [],
                                         approvalSocket: String? = nil,
                                         requireRelayApproval: Bool = false,
                                         machineAliases: [String: String] = [:]) throws {
        let data = try helperConfig(relayURL: relayURL,
                                    clientToken: clientToken,
                                    machines: machines,
                                    machineTokenHashes: machineTokenHashes,
                                    directMachines: directMachines,
                                    approvalSocket: approvalSocket,
                                    requireRelayApproval: requireRelayApproval,
                                    machineAliases: machineAliases)
        try write(data, to: url)
    }

    // MARK: - 私有实现

    /// MCP 配置文件的外层结构。
    /// 字段声明顺序即编码顺序（command 在前、args 在后），与文档示例一致。
    private struct MCPConfigPayload: Encodable {
        let mcpServers: [String: MCPServerPayload]
    }

    /// 单个 MCP server 的声明（stdio：command + args）。
    private struct MCPServerPayload: Encodable {
        let command: String
        let args: [String]
    }

    /// 紧凑编码；不转义斜杠，落盘后便于人工排查路径。
    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        do {
            return try encoder.encode(value)
        } catch {
            throw MCPConfigBuilderError.io(
                "MCP 配置序列化失败：\(error.localizedDescription)")
        }
    }

    /// 父目录 0700、原子写入、文件 0600（与 ConfigStore.save 的约定一致）。
    private static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory,
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            // createDirectory 不会修改已存在目录的权限，显式收紧为 0700。
            try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                  ofItemAtPath: directory.path)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: url.path)
        } catch {
            throw MCPConfigBuilderError.io(
                "写入配置文件失败：\(url.path)：\(error.localizedDescription)")
        }
    }
}
