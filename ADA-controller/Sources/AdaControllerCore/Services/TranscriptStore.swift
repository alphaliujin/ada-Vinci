// TranscriptStore.swift
// 会话转录的落盘存储。
//
// 职责（设计文档 §6.9）：
// - 每个会话一个文件：<uuid 小写>.json，目录默认 sessions/；
// - 目录 0700、文件 0600（init 创建目录时收紧权限，save 写入后再收紧文件权限）；
// - JSONEncoder 使用 .sortedKeys + ISO8601 日期，原子写入，便于人工阅读与
//   跨版本稳定 diff；
// - list() 面向侧栏，必须非抛出：损坏/不可读的文件静默跳过；
// - 排序：updatedAt 降序（最近活跃优先），并列时 createdAt 降序，
//   再并列按 id 字符串升序，保证结果确定。
//
// 设计取舍：
// - store 为值语义的轻量 struct，只持有目录 URL；文件系统是唯一状态来源，
//   启动时无需预加载索引；
// - save() 原样持久化调用方设置的 updatedAt，不在这里改写时间戳
//   （时间语义由归约/控制器层决定）；
// - delete() 幂等：删除不存在的会话不是错误，方便调用方重试；
// - 错误统一映射为 TranscriptStoreError，消息为中文且包含路径与底层原因。

import Foundation

/// 会话转录读写的错误类型。
public enum TranscriptStoreError: Error, Equatable, Sendable {
    /// 指定 id 的会话文件不存在。
    case notFound(UUID)
    /// 读取或 JSON 解析失败（消息包含路径与底层原因）。
    case readFailed(String)
    /// 序列化或写入/删除失败（消息包含路径与底层原因）。
    case writeFailed(String)
}

extension TranscriptStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound(let id):
            return "会话不存在：\(id.uuidString)"
        case .readFailed(let message), .writeFailed(let message):
            return message
        }
    }
}

/// 基于「每会话一个 JSON 文件」的转录存储。
public struct TranscriptStore: Sendable {
    /// 会话文件所在目录（通常为 AppPaths.sessionsDirectory）。
    public let directory: URL

    /// 创建存储；目录不存在时创建（0700），已存在时把权限收紧为 0700。
    ///
    /// init 不抛出：即使创建失败（例如只读卷），也只在后续 save() 时以
    /// .writeFailed 暴露问题，避免构造阶段就把 App 启动卡死。
    public init(directory: URL) {
        self.directory = directory
        try? Self.ensureDirectory(directory)
    }

    /// 列出全部有效会话，按 updatedAt 降序排列。
    ///
    /// 容错约定（面向侧栏，绝不抛错）：
    /// - 目录不存在或不可读：返回空数组；
    /// - 跳过隐藏文件（如 .DS_Store）与非 .json 文件；
    /// - 损坏或不可读的 .json 文件静默忽略，不影响其他会话。
    public func list() -> [ChatSession] {
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]) else {
            return []
        }
        let decoder = Self.makeDecoder()
        var sessions: [ChatSession] = []
        for url in urls {
            guard url.pathExtension.lowercased() == "json" else { continue }
            // 只接受普通文件；同名目录等特殊情况一律跳过。
            if let values = try? url.resourceValues(forKeys: keys),
               values.isRegularFile == false {
                continue
            }
            guard let data = try? Data(contentsOf: url),
                  let session = try? decoder.decode(ChatSession.self, from: data) else {
                continue
            }
            sessions.append(session)
        }
        // 三级排序保证结果确定：updatedAt 降序 → createdAt 降序 → id 升序。
        return sessions.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// 加载指定会话。
    ///
    /// - 文件不存在：抛 .notFound；
    /// - 读取失败：抛 .readFailed；
    /// - JSON 解析失败：抛 .readFailed（消息指明 JSON）。
    public func load(id: UUID) throws -> ChatSession {
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TranscriptStoreError.notFound(id)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw TranscriptStoreError.readFailed(
                "读取会话文件失败：\(url.path)：\(error.localizedDescription)")
        }
        do {
            return try Self.makeDecoder().decode(ChatSession.self, from: data)
        } catch {
            throw TranscriptStoreError.readFailed(
                "会话文件 JSON 解析失败：\(url.path)：\(error.localizedDescription)")
        }
    }

    /// 保存（或覆盖）会话。
    ///
    /// 原样持久化传入的 updatedAt；目录 0700、原子写入、文件 0600。
    public func save(_ session: ChatSession) throws {
        let url = fileURL(for: session.id)
        let data: Data
        do {
            data = try Self.makeEncoder().encode(session)
        } catch {
            throw TranscriptStoreError.writeFailed(
                "会话序列化失败：\(error.localizedDescription)")
        }
        do {
            // 目录可能已被外部删除：save 时再确保一次（幂等）。
            try Self.ensureDirectory(directory)
            try data.write(to: url, options: .atomic)
            // 原子写入产生的文件权限取决于 umask，显式收紧为 0600。
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: url.path)
        } catch {
            throw TranscriptStoreError.writeFailed(
                "保存会话失败：\(url.path)：\(error.localizedDescription)")
        }
    }

    /// 删除指定会话；文件不存在视为成功（幂等）。
    public func delete(id: UUID) throws {
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw TranscriptStoreError.writeFailed(
                "删除会话文件失败：\(url.path)：\(error.localizedDescription)")
        }
    }

    // MARK: - 私有实现

    /// 会话文件位置：<uuid 小写>.json（UUID.uuidString 默认大写，需转小写）。
    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString.lowercased()).json",
                                         isDirectory: false)
    }

    /// 创建目录（含中间层级）并把权限显式设为 0700。
    /// createDirectory 不会修改已存在目录的权限，因此需要额外的 setAttributes。
    private static func ensureDirectory(_ url: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700],
                                      ofItemAtPath: url.path)
    }

    /// 统一的编码配置：键排序 + ISO8601 日期。
    /// 每次新建实例，避免 JSONEncoder 的可变配置在调用方之间共享。
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// 与编码配置对称的解码配置。
    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
