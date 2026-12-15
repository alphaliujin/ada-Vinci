// SessionLogService.swift
// 控制端会话日志服务：目录、log.md、分片文件、字节计数与轮转。
//
// 设计要点：
// - 日志根路径为空即停用；启用后每个会话在根路径下按创建时间建目录；
// - 目录内 log.md 记录会话元信息（发起/最后修改时间、名称、绑定主机）；
// - 会话内容按分片追加写入 session-MM-dd-HH-mm-ss.md，已有分片轮转后不再修改；
// - 自动轮转：当前分片 > 32768 字节、空闲 >= 60 秒且 AI 不在执行轮次时切新分片；
// - manualRotate 立即刷盘并切新分片；flush/finishSession 供切换与退出时落盘；
// - 所有磁盘错误只通过 errorHandler 上报，绝不阻塞聊天流程。
//
// 并发语义：@MainActor；文件句柄、定时任务与 @Published 进度只在主线程读写。

import Combine
import Foundation

@MainActor
public final class SessionLogService: ObservableObject {

    /// 单个分片的大小上限（字节）：超过后才允许自动轮转；也是进度条的 100%。
    public static let maxSessionFileBytes: Int64 = 400 * 1024
    /// 自动轮转所需的空闲时间（秒）：距最后一次内容追加。
    public static let idleRotationInterval: TimeInterval = 60

    /// 当前分片大小（字节），供进度条绑定。
    @Published public private(set) var currentFileSize: Int64 = 0
    /// 日志功能是否已为当前会话启用。
    @Published public private(set) var isActive: Bool = false
    /// 当前写入的分片文件；未启用时为 nil。
    @Published public private(set) var currentFileURL: URL?

    /// 当前会话在日志根目录下的目录名（由 beginSession 生成/沿用）。
    public private(set) var directoryName: String?
    /// 可操作的错误回调（由 ChatController 接到应用日志）；消息中文且不含敏感值。
    public var errorHandler: (@MainActor (String) -> Void)?

    /// 当前分片占 400 KB 的比例（可超过 1）。
    public var progress: Double {
        Double(currentFileSize) / Double(Self.maxSessionFileBytes)
    }

    private struct Metadata {
        var createdAt: Date
        var title: String
        var boundMachines: [String]
    }

    private let fileManager = FileManager.default
    private let clock: @MainActor () -> Date
    private let startTimer: Bool
    private let rotationCheckInterval: TimeInterval

    private var sessionDirectory: URL?
    private var metadata: Metadata?
    private var fileHandle: FileHandle?
    private var isTurnActive = false
    private var lastActivityAt: Date = Date()
    private var rotationTask: Task<Void, Never>?

    public init(clock: @escaping @MainActor () -> Date = { Date() },
                startTimer: Bool = true,
                rotationCheckInterval: TimeInterval = 5) {
        self.clock = clock
        self.startTimer = startTimer
        self.rotationCheckInterval = rotationCheckInterval
    }

    // MARK: - 会话生命周期

    /// 开始记录指定会话。会先结束上一个活动会话的日志（落盘、关闭句柄）。
    /// logPath 为空或空白时停用日志（不创建任何文件/目录）。
    public func beginSession(_ session: ChatSession, logPath: String?) {
        finishSession()
        guard let path = logPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return }
        let rootURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath,
                          isDirectory: true)
        do {
            try ensureRootDirectory(rootURL)
            let resolvedRoot = rootURL.resolvingSymlinksInPath()
            let dirName: String
            if let saved = session.sessionLogDirectory?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !saved.isEmpty, !saved.contains("/"), saved != ".", saved != ".." {
                dirName = saved
            } else {
                dirName = uniqueDirectoryName(base: directoryNameString(session.createdAt),
                                              in: resolvedRoot)
            }
            let dirURL = resolvedRoot.appendingPathComponent(dirName, isDirectory: true)
            try ensureSessionDirectory(dirURL)

            self.sessionDirectory = dirURL
            self.directoryName = dirName
            self.metadata = Metadata(createdAt: session.createdAt,
                                     title: session.title,
                                     boundMachines: session.boundMachines)

            if let latest = latestSessionFile(in: dirURL) {
                let (handle, size) = try openAppendHandle(at: latest)
                let modified = (try? latest.resourceValues(
                    forKeys: [.contentModificationDateKey]).contentModificationDate) ?? clock()
                self.fileHandle = handle
                self.currentFileURL = latest
                self.currentFileSize = size
                self.lastActivityAt = modified
            } else {
                let url = uniqueSessionFileURL(in: dirURL, at: session.createdAt)
                try createEmptyFile(at: url)
                let (handle, size) = try openAppendHandle(at: url)
                self.fileHandle = handle
                self.currentFileURL = url
                self.currentFileSize = size
                self.lastActivityAt = clock()
            }
            try writeLogMD(lastModified: clock())
            isActive = true
            startTimerIfNeeded()
        } catch {
            closeHandle()
            resetActiveState()
            errorHandler?("初始化会话日志失败：\(error.localizedDescription)")
        }
    }

    /// 向当前分片追加一条消息；写入前检查是否满足自动轮转条件。
    public func append(_ message: ChatMessage, title: String, boundMachines: [String]) {
        guard isActive else { return }
        // 思考过程等默认不展示的内容不写入日志（与界面显示保持一致）。
        guard let entry = SessionLogMarkdown.entry(for: message) else { return }
        metadata?.title = title
        metadata?.boundMachines = MachineNames.normalized(boundMachines)
        checkForRotation()
        guard let handle = fileHandle else { return }
        let data = Data(entry.utf8)
        do {
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: data)
            currentFileSize += Int64(data.count)
            let now = clock()
            lastActivityAt = now
            try writeLogMD(lastModified: now)
        } catch {
            errorHandler?("写入会话日志失败：\(error.localizedDescription)")
        }
    }

    /// 会话标题/绑定主机变化：立即刷新 log.md，不改写分片内容。
    public func updateTitle(_ title: String, boundMachines: [String]) {
        metadata?.title = title
        metadata?.boundMachines = MachineNames.normalized(boundMachines)
        guard isActive else { return }
        do {
            try writeLogMD(lastModified: clock())
        } catch {
            errorHandler?("更新会话日志信息失败：\(error.localizedDescription)")
        }
    }

    /// 同步当前轮次是否执行中（AI 思考/工具调用期间禁止自动轮转）。
    public func setTurnActive(_ active: Bool) {
        isTurnActive = active
    }

    /// 自动轮转检查：超过 400KB、空闲 >= 60 秒且当前轮次已结束时切新分片。
    public func checkForRotation() {
        guard isActive, !isTurnActive,
              currentFileSize > Self.maxSessionFileBytes else { return }
        let now = clock()
        guard now.timeIntervalSince(lastActivityAt) >= Self.idleRotationInterval else { return }
        performRotation(to: now)
    }

    /// 手动保存：立即刷盘当前分片并新建下一个分片（无条件，无论大小/空闲）。
    public func manualRotate() {
        guard isActive else { return }
        performRotation(to: clock())
    }

    /// 刷盘当前分片并刷新 log.md 的最后修改时间。
    public func flush() {
        guard isActive else { return }
        do {
            try fileHandle?.synchronize()
            try writeLogMD(lastModified: clock())
        } catch {
            errorHandler?("保存会话日志失败：\(error.localizedDescription)")
        }
    }

    /// 结束当前会话日志：刷盘、更新 log.md、关闭句柄并停止定时检查。
    public func finishSession() {
        cancelTimer()
        let hadState = isActive || fileHandle != nil || sessionDirectory != nil
        guard hadState else {
            resetActiveState()
            return
        }
        let now = clock()
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil
        if sessionDirectory != nil, metadata != nil {
            do {
                try writeLogMD(lastModified: now)
            } catch {
                errorHandler?("保存会话日志失败：\(error.localizedDescription)")
            }
        }
        resetActiveState()
    }

    /// 应用退出入口：结束并停止定时任务（幂等）。
    public func shutdown() {
        finishSession()
        cancelTimer()
    }

    // MARK: - 轮转

    private func performRotation(to date: Date) {
        do {
            try fileHandle?.synchronize()
            try fileHandle?.close()
            fileHandle = nil
            try writeLogMD(lastModified: date)
            guard let dir = sessionDirectory else { return }
            let url = uniqueSessionFileURL(in: dir, at: date)
            try createEmptyFile(at: url)
            let (handle, size) = try openAppendHandle(at: url)
            fileHandle = handle
            currentFileURL = url
            currentFileSize = size
            lastActivityAt = date
        } catch {
            errorHandler?("轮转会话日志失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 定时检查

    private func startTimerIfNeeded() {
        cancelTimer()
        guard startTimer, rotationCheckInterval > 0 else { return }
        let interval = rotationCheckInterval
        rotationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.checkForRotation()
            }
        }
    }

    private func cancelTimer() {
        rotationTask?.cancel()
        rotationTask = nil
    }

    // MARK: - 日志文件（log.md）

    private func writeLogMD(lastModified: Date) throws {
        guard let dir = sessionDirectory, let meta = metadata else { return }
        let machines = meta.boundMachines.isEmpty
            ? "本机会话" : meta.boundMachines.joined(separator: "、")
        let text = [
            "# 会话日志",
            "",
            "- 会话发起时间：\(SessionLogMarkdown.timestamp(meta.createdAt))",
            "- 最后一次修改时间：\(SessionLogMarkdown.timestamp(lastModified))",
            "- 会话名称：\(meta.title)",
            "- 会话绑定主机：\(machines)",
            "",
        ].joined(separator: "\n")
        let url = dir.appendingPathComponent("log.md", isDirectory: false)
        try Data(text.utf8).write(to: url, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600],
                                       ofItemAtPath: url.path)
    }

    // MARK: - 路径与目录

    private func directoryNameString(_ date: Date) -> String {
        format(date, "yyyyMMdd-HHmmss")
    }

    private func sessionFileNameString(_ date: Date) -> String {
        "session-\(format(date, "MM-dd-HH-mm-ss"))"
    }

    private func format(_ date: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    private func uniqueDirectoryName(base: String, in root: URL) -> String {
        var candidate = base
        var suffix = 2
        while fileManager.fileExists(atPath: root.appendingPathComponent(candidate).path) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    private func uniqueSessionFileURL(in dir: URL, at date: Date) -> URL {
        let base = sessionFileNameString(date)
        var candidate = base + ".md"
        var suffix = 2
        while fileManager.fileExists(atPath: dir.appendingPathComponent(candidate).path) {
            candidate = "\(base)-\(suffix).md"
            suffix += 1
        }
        return dir.appendingPathComponent(candidate, isDirectory: false)
    }

    /// 目录内最新的 session-*.md（按修改时间，其次文件名）。
    private func latestSessionFile(in dir: URL) -> URL? {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return nil }
        let sessionFiles = entries.filter { url in
            let name = url.lastPathComponent
            guard name.hasPrefix("session-"), url.pathExtension.lowercased() == "md" else {
                return false
            }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            return values?.isRegularFile != false
        }
        return sessionFiles.max { lhs, rhs in
            let lDate = (try? lhs.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lDate != rDate { return lDate < rDate }
            return lhs.lastPathComponent < rhs.lastPathComponent
        }
    }

    private func ensureRootDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw SessionLogError.io("日志路径不是目录：\(url.path)")
            }
            return
        }
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
    }

    private func ensureSessionDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw SessionLogError.io("会话日志路径不是目录：\(url.path)")
            }
        } else {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        try? fileManager.setAttributes([.posixPermissions: 0o700],
                                       ofItemAtPath: url.path)
    }

    private func createEmptyFile(at url: URL) throws {
        guard fileManager.createFile(atPath: url.path, contents: nil,
                                     attributes: [.posixPermissions: 0o600]) else {
            throw SessionLogError.io("创建会话日志文件失败：\(url.path)")
        }
        try? fileManager.setAttributes([.posixPermissions: 0o600],
                                       ofItemAtPath: url.path)
    }

    private func openAppendHandle(at url: URL) throws -> (FileHandle, Int64) {
        let handle = try FileHandle(forUpdating: url)
        let end = try handle.seekToEnd()
        return (handle, Int64(end))
    }

    private func closeHandle() {
        try? fileHandle?.close()
        fileHandle = nil
    }

    private func resetActiveState() {
        fileHandle = nil
        sessionDirectory = nil
        metadata = nil
        directoryName = nil
        currentFileURL = nil
        currentFileSize = 0
        isActive = false
        isTurnActive = false
        lastActivityAt = clock()
    }
}

private enum SessionLogError: LocalizedError {
    case io(String)

    var errorDescription: String? {
        switch self {
        case .io(let message): return message
        }
    }
}
