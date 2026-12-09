// SessionBinding.swift
// 会话绑定解析：按“机器名 + 来源（relay/直连）”拆分允许列表。
//
// 规则：
// - 名字出现在 session.directBindings 中 → 必须按 UUID 在当前配置中找到同名
//   直连机器；找不到就报错，绝不回退到 relay 或同名的新机器；
// - 其余名字（含旧转录与已删除的 relay 机器）按 relay 处理，保持既有行为；
// - 只有 relayNames 非空才需要 relay token；纯直连会话无需 token。

import Foundation

public enum SessionBindingError: Error, Equatable, Sendable {
    /// 会话保存的直连 UUID 在当前配置中不存在（或名称与 UUID 不匹配）。
    case missingDirectMachine(name: String, id: UUID)
}

extension SessionBindingError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingDirectMachine(let name, let id):
            return "会话绑定的直连机器「\(name)」已不存在"
                + "（标识 \(id.uuidString.lowercased())）。"
                + "请新建会话重新选择主机；不会自动改连同名机器或 relay。"
        }
    }
}

/// 一次会话的远端允许列表（按 boundMachines 顺序）。
public struct SessionBinding: Equatable, Sendable {
    public var relayNames: [String]
    public var directIDs: [UUID]

    public init(relayNames: [String], directIDs: [UUID]) {
        self.relayNames = relayNames
        self.directIDs = directIDs
    }

    /// 是否需要 relay client token。
    public var requiresRelayToken: Bool { !relayNames.isEmpty }

    /// 是否需要加载 ada 远端工具（relay 或直连任一存在）。
    public var allowsRemoteTools: Bool { !relayNames.isEmpty || !directIDs.isEmpty }

    /// 解析会话绑定；缺失/被删除的直连身份直接抛错。
    public static func resolve(session: ChatSession,
                               config: AppConfig) throws -> SessionBinding {
        var relayNames: [String] = []
        var directIDs: [UUID] = []
        for name in MachineNames.normalized(session.boundMachines) {
            guard let id = session.directBindings[name] else {
                relayNames.append(name)
                continue
            }
            guard config.directMachines.contains(where: { $0.id == id && $0.name == name }) else {
                throw SessionBindingError.missingDirectMachine(name: name, id: id)
            }
            if !directIDs.contains(id) { directIDs.append(id) }
        }
        return SessionBinding(relayNames: relayNames, directIDs: directIDs)
    }
}
