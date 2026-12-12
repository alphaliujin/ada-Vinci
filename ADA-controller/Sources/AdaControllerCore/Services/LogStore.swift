// LogStore.swift
// 有界环形日志缓冲（内存）+ 可选 NDJSON 文件日志。
//
// 职责（设计文档 §6.10）：
// - 内存中保留最近 capacity 条结构化日志（时间/级别/来源/文本），
//   actor 串行化追加与读取，UI 可安全地从任意上下文调用；
// - 所有文本在入缓冲前经 SecretMasker 全局掩码：日志、导出数据与文件里
//   永远不会出现原始密钥（设计文档 §6.8 安全约定）；
// - 可选 fileURL：每追加一条日志，向文件追加一行掩码后的 NDJSON
//   （LogEntry 的 ISO8601 JSON 编码 + 换行），便于事后排查；文件超过
//   maxFileBytes 时轮转为 `<name>.1`（只保留一份旧文件），不会无限增长；
// - 文件日志是尽力而为：目录 0700、文件 0600，任何文件错误都被静默吞掉，
//   日志系统本身绝不能崩溃、抛错或阻塞主流程。
//
// 设计取舍：
// - 环形缓冲在上限之上 removeFirst 而非整体重建，容量常为 2000 内，
//   开销可忽略；
// - exportData() 输出人类可读的纯文本行（时间 + 级别 + 来源 + 文本），
//   供「导出日志」保存为 .txt；文件日志则是机器可解析的 NDJSON，两者用途不同；
// - capacity ≤ 0 按 1 处理，杜绝 0 容量导致 removeFirst 越界。

import Foundation

/// 日志级别；rawValue 固定为小写，进入导出格式与文件日志。
public enum LogLevel: String, Codable, Sendable, CaseIterable {
    case debug
    case info
    case warn
    case error
}

/// 一条结构化日志。
public struct LogEntry: Identifiable, Codable, Equatable, Sendable {
    /// 条目 id（供 SwiftUI 列表增量更新）。
    public var id: UUID
    /// 产生时间。
    public var timestamp: Date
    /// 级别。
    public var level: LogLevel
    /// 来源（relay、helper stderr、claude stderr、控制通道、应用生命周期等）。
    public var source: String
    /// 日志文本（入缓冲前已被掩码）。
    public var text: String

    /// 逐字段构造；id 与时间戳可注入，便于测试与批量导入。
    public init(id: UUID = UUID(),
                timestamp: Date = Date(),
                level: LogLevel,
                source: String,
                text: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.source = source
        self.text = text
    }
}

/// 线程安全（actor 隔离）的环形日志存储。
public actor LogStore {
    /// 环形缓冲上限（至少为 1）。
    private let capacity: Int
    /// 可选的 NDJSON 文件日志位置；nil 表示只保留内存日志。
    private let fileURL: URL?
    /// 单个文件的大小上限（字节）；达到后在下次追加前轮转。
    private let maxFileBytes: Int
    /// 内存环形缓冲，最旧在前、最新在后。
    private var entries: [LogEntry] = []

    /// 创建日志存储。
    /// - Parameters:
    ///   - capacity: 内存中保留的最大条数；≤ 0 按 1 处理。
    ///   - fileURL: 可选的日志文件路径（父目录不存在时在首次写入时创建）。
    ///   - maxFileBytes: 单个日志文件的大小上限（字节，默认 10 MiB）；
    ///     达到上限后在下次追加前轮转为 `<name>.1`（覆盖旧备份）。
    public init(capacity: Int = 1000,
                fileURL: URL? = nil,
                maxFileBytes: Int = 10 << 20) {
        self.capacity = max(1, capacity)
        self.fileURL = fileURL
        self.maxFileBytes = max(1, maxFileBytes)
    }

    /// 追加一条日志。
    ///
    /// 文本先经 SecretMasker 掩码再入缓冲与落盘；不抛错，文件写入失败静默忽略。
    public func append(level: LogLevel, source: String, text: String) {
        let entry = LogEntry(level: level,
                             source: source,
                             text: SecretMasker.mask(text))
        entries.append(entry)
        // 超出上限时淘汰最旧条目，只保留最新 capacity 条。
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
        appendToFile(entry)
    }

    /// 当前全部日志，按最旧→最新排列。
    public func snapshot() -> [LogEntry] {
        entries
    }

    /// 导出为 UTF-8 纯文本：每行
    /// "<ISO8601 时间> [<级别>] <来源>: <文本>"，非空时以换行结尾。
    public func exportData() -> Data {
        guard !entries.isEmpty else { return Data() }
        let formatter = ISO8601DateFormatter()
        let lines = entries.map { entry in
            "\(formatter.string(from: entry.timestamp)) [\(entry.level.rawValue)] "
            + "\(entry.source): \(entry.text)"
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// 掩码文本中的疑似密钥；对外的便捷入口，行为与 SecretMasker.mask 一致。
    public func maskSecrets(in text: String) -> String {
        SecretMasker.mask(text)
    }

    // MARK: - 私有实现

    /// 向文件追加一行掩码后的 NDJSON。
    ///
    /// 约定（尽力而为，全部错误静默）：
    /// - 父目录以 0700 创建并收紧；
    /// - 文件以 0600 创建，每次追加后再显式收紧一次（防历史文件权限过宽）；
    /// - 使用 JSONEncoder(.sortedKeys, .iso8601) 保证单行、可逐行解码。
    private func appendToFile(_ entry: LogEntry) {
        guard let fileURL else { return }
        do {
            let fileManager = FileManager.default
            let directory = fileURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory,
                                            withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            // createDirectory 不会修改已存在目录的权限，显式收紧。
            try fileManager.setAttributes([.posixPermissions: 0o700],
                                          ofItemAtPath: directory.path)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            var line = try encoder.encode(entry)
            line.append(0x0A) // '\n'：保证 NDJSON 一行一条。

            // 达到大小上限：当前文件轮转为 <name>.1（覆盖旧备份），
            // 新文件从空开始，长期运行也不会占满磁盘。
            if let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path),
               let size = attributes[.size] as? NSNumber,
               size.intValue >= maxFileBytes {
                let backup = fileURL.appendingPathExtension("1")
                try? fileManager.removeItem(at: backup)
                try? fileManager.moveItem(at: fileURL, to: backup)
            }

            // 首次写入时以 0600 创建文件；已存在则直接追加。
            if !fileManager.fileExists(atPath: fileURL.path) {
                guard fileManager.createFile(
                    atPath: fileURL.path,
                    contents: nil,
                    attributes: [.posixPermissions: 0o600]) else {
                    return
                }
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
            try fileManager.setAttributes([.posixPermissions: 0o600],
                                          ofItemAtPath: fileURL.path)
        } catch {
            // 文件日志失败必须完全静默：日志绝不能影响主流程或向调用方抛错。
            // 内存环形缓冲仍然完整，UI 侧不会丢失该条日志。
        }
    }
}
