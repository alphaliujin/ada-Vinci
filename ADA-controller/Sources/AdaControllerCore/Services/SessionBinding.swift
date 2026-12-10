// SessionBinding.swift
// 会话绑定解析：按“机器名 + 来源（relay/直连）”拆分允许列表。
//
// 规则（每个绑定主机先判定连接路径，再决定使用哪条连接）：
// - 名字出现在 session.directBindings 中 → 必须按 UUID 在当前配置中找到同名
//   直连机器；找不到就报错，绝不回退到 relay 或同名的新机器；
// - 没有直连 UUID 记录的绑定名（旧转录/手动构造）→ 按当前配置判定：
//   同名直连机器存在则走直连（使用其当前 UUID），否则按 relay 处理；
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
            if let id = session.directBindings[name] {
                guard config.directMachines.contains(where: {
                    $0.id == id
                        && $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == name
                }) else {
                    throw SessionBindingError.missingDirectMachine(name: name, id: id)
                }
                if !directIDs.contains(id) { directIDs.append(id) }
                continue
            }
            // 未记录直连标识：按当前配置判断这台主机走直连还是中继。
            if let direct = config.directMachines.first(where: {
                $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == name
            }) {
                if !directIDs.contains(direct.id) { directIDs.append(direct.id) }
                continue
            }
            relayNames.append(name)
        }
        return SessionBinding(relayNames: relayNames, directIDs: directIDs)
    }
}
