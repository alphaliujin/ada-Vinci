// JSONLineCodec.swift
// NDJSON（每行一个 JSON 对象）的编码 / 解码辅助。
//
// 职责：
// - line(_:)：把 [String: Any] 序列化为「紧凑 + 键排序」JSON 并追加行尾 "\n"，
//   用于 stdin 控制通道与测试断言（相同语义产出稳定文本）；
// - object(from:)：把一行 Data 解析回 [String: Any]；解析失败或顶层不是对象时
//   返回 nil，绝不抛错（调用方按 fail closed 处理未知输入）。
//
// 与 ControlChannel 内部的序列化选项保持一致（sortedKeys）；这里额外暴露为
// 公共工具，供 ClaudeProcessService 的测试与后续会话存储复用。

import Foundation

/// NDJSON 单行 JSON 对象的编解码器（无状态）。
public enum JSONLineCodec {

    /// 把 JSON 对象编码为一行：紧凑 + 键排序 + UTF-8 + 结尾换行。
    ///
    /// - Throws: JSONSerialization 的序列化错误（对象含非 JSON 值时才可能发生）。
    public static func line(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object,
                                              options: [.sortedKeys])
        data.append(0x0A) // "\n"
        return data
    }

    /// 把一行字节解析为 JSON 对象；非法 JSON 或顶层不是对象时返回 nil。
    public static func object(from line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }
}

/// NDJSON 单行硬上限。
///
/// file_read 单次最多读取 32 MiB，base64 编码后约 43 MiB；64 MiB 留出信封与
/// JSON 转义的余量，同时保证任何不受信任的对端都无法用「永不换行」的字节流
/// 让本地缓冲无限增长。
public enum NDJSONLimits {
    /// 单行最大字节数（64 MiB）。
    public static let maxLineBytes = 64 << 20
}

/// 增量行切分器：把任意分块的字节流切成完整行（不含行尾换行）。
///
/// 语义：
/// - append 返回本次能够凑齐的全部完整行，顺序与输入一致；
/// - 行尾 `\n` 被去掉；`\r\n` 的行尾 `\r` 一并去掉（容忍 Windows 风格）；
/// - 空行对应一个空 `Data`（调用方自行决定是否忽略）；
/// - 末尾不完整的残余留在内部，等下一块数据到来（流结束时的残余不自动产出）；
/// - 未成形残余超过 maxLineBytes 时丢弃并置 overflowed；调用方据此按协议错误
///   终止会话，防止无换行字节流撑爆内存。
///
/// 作为值类型使用（每次流各自持有一个实例），mutating append 串行调用即可。
public struct LineSplitter: Sendable {
    /// 尚未凑成完整行的残余字节。
    private var buffer = Data()
    /// 单行上限（字节）。
    private let maxLineBytes: Int
    /// 是否已因单行超限而丢弃缓冲；置位后 append 不再接收数据。
    public private(set) var overflowed = false

    /// 创建一个空切分器。
    /// - Parameter maxLineBytes: 单行上限，默认 64 MiB。
    public init(maxLineBytes: Int = NDJSONLimits.maxLineBytes) {
        self.maxLineBytes = max(1, maxLineBytes)
    }

    /// 追加一块数据并返回其中所有完整行。
    public mutating func append(_ chunk: Data) -> [Data] {
        guard !overflowed else { return [] }
        buffer.append(chunk)
        var lines: [Data] = []
        // 反复定位换行：每次取 [startIndex, newlineIndex) 为一行并推进缓冲。
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            var line = Data(buffer[buffer.startIndex..<newlineIndex])
            if line.last == 0x0D {
                line.removeLast()
            }
            lines.append(line)
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
        }
        if buffer.count > maxLineBytes {
            overflowed = true
            buffer.removeAll()
        }
        return lines
    }
}
