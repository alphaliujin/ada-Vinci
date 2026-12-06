// UserTurnEncoder.swift
// 把用户输入编码为 claude CLI stream-json 输入格式的一行 NDJSON。
//
// 设计文档 §6.5 的输入契约（每轮向 stdin 写一行，结尾换行；
// 保持 stdin 打开即可连续多轮）：
//   {"type":"user","message":{"role":"user","content":[{"type":"text","text":"..."}]},
//    "parent_tool_use_id":null}
//
// 关注机器：界面当前选中的被控机器会以
// 「[控制端上下文] 当前关注机器：<machine>\n\n」前缀注入用户文本，
// 便于模型在含混指令下选择正确目标；机器名去首尾空白，空白视为未选择。

import Foundation

/// 用户轮次编码错误。
public enum UserTurnEncoderError: Error, Equatable, Sendable {
    /// JSON 序列化失败（对象只含 String/Array/Dictionary/NSNull，正常不会发生）。
    case encodingFailed(String)
}

extension UserTurnEncoderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .encodingFailed(let message):
            return "用户输入编码失败：\(message)"
        }
    }
}

/// stream-json 用户轮次的编码器。
public enum UserTurnEncoder {

    /// 构造 stream-json 的 user 消息对象（尚未序列化成行）。
    ///
    /// `parent_tool_use_id` 固定为 NSNull（顶层用户轮次不属于任何工具调用）。
    public static func messageObject(text: String,
                                     focusMachine: String?) -> [String: Any] {
        let finalText = prefixedText(text, focusMachine: focusMachine)
        let content: [[String: Any]] = [["type": "text", "text": finalText]]
        let message: [String: Any] = ["role": "user", "content": content]
        return [
            "type": "user",
            "message": message,
            "parent_tool_use_id": NSNull(),
        ]
    }

    /// 编码一行 NDJSON：完整 JSON 对象 + 结尾换行。
    public static func line(text: String, focusMachine: String?) throws -> Data {
        let object = messageObject(text: text, focusMachine: focusMachine)
        do {
            var data = try JSONSerialization.data(withJSONObject: object)
            data.append(0x0A)
            return data
        } catch {
            throw UserTurnEncoderError.encodingFailed(error.localizedDescription)
        }
    }

    // MARK: - 私有实现

    /// 关注机器非空（去空白后）时拼接控制端上下文前缀。
    private static func prefixedText(_ text: String, focusMachine: String?) -> String {
        guard let machine = focusMachine?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !machine.isEmpty else {
            return text
        }
        return "[控制端上下文] 当前关注机器：\(machine)\n\n" + text
    }
}
