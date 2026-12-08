// AgentCatalog.swift
// 发现 Claude Code 自定义 agent（~/.claude/agents 与工作区 .claude/agents）。
//
// 职责：为设置界面提供可选择的 agent 列表。只读取每个 .md 文件 YAML
// frontmatter 中的 name 与 description，绝不读取或展示提示词正文。
//
// 约定：
// - 同名 agent 以工作区定义优先（与 CLI 项目级覆盖用户级的语义一致）；
// - 解析保持宽容：无 frontmatter 时名称回落到文件名、说明为空；
//   无法读取或非 UTF-8 的文件直接跳过，不影响其他 agent；
// - 目录不存在视为「没有 agent」，返回空数组，不创建目录。

import Foundation

/// 一个可从设置中选择的 Claude 自定义 agent。
public struct AgentDescriptor: Identifiable, Equatable, Sendable {
    /// agent 定义所在层级。
    public enum Source: String, Sendable {
        /// 用户级：~/.claude/agents。
        case user
        /// 工作区：<workspace>/.claude/agents。
        case project
    }

    /// agent 名称（frontmatter name；--agent 使用的值）。
    public let name: String
    /// 一句话说明（frontmatter description）；缺失时为空串。
    public let description: String
    /// 定义来源层级。
    public let source: Source
    /// 定义文件路径（只用于界面展示来源，不读取正文）。
    public let fileURL: URL

    /// SwiftUI ForEach 的稳定标识：同名只会保留一个（工作区优先）。
    public var id: String { name }

    public init(name: String, description: String, source: Source, fileURL: URL) {
        self.name = name
        self.description = description
        self.source = source
        self.fileURL = fileURL
    }
}

/// Claude 自定义 agent 的只读发现器。
public enum AgentCatalog {

    /// 用户级 agents 目录：~/.claude/agents。
    public static var userAgentsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/agents", isDirectory: true)
    }

    /// 指定工作区下的 agents 目录：<workspace>/.claude/agents。
    public static func projectAgentsDirectory(for workspaceURL: URL) -> URL {
        workspaceURL.appendingPathComponent(".claude/agents", isDirectory: true)
    }

    /// 扫描用户级与工作区 agents。
    ///
    /// - Parameters:
    ///   - workspaceURL: CLI 的工作目录；nil 时使用 AppPaths.workspaceURL。
    ///   - userDirectory: 用户级目录覆盖（测试注入）；nil 时使用默认位置。
    /// - Returns: 按名称排序的 agent 列表；同名时工作区定义覆盖用户级定义。
    public static func agents(workspaceURL: URL? = nil,
                              userDirectory: URL? = nil) -> [AgentDescriptor] {
        let user = scan(directory: userDirectory ?? userAgentsDirectory, source: .user)
        let project = scan(directory: projectAgentsDirectory(
            for: workspaceURL ?? AppPaths.workspaceURL), source: .project)

        var byName: [String: AgentDescriptor] = [:]
        for agent in user { byName[agent.name] = agent }
        // 工作区定义后写入，覆盖同名用户级定义（与 CLI 的项目级优先一致）。
        for agent in project { byName[agent.name] = agent }

        return byName.values.sorted { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.source.rawValue < rhs.source.rawValue
        }
    }

    // MARK: - 私有实现

    /// 扫描单个目录；目录不存在或不可读取时返回空数组。
    static func scan(directory: URL, source: AgentDescriptor.Source) -> [AgentDescriptor] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]) else {
            return []
        }
        return urls
            .filter { $0.pathExtension.lowercased() == "md" }
            .compactMap { descriptor(fileURL: $0, source: source) }
    }

    /// 解析一个 agent 文件；无法读取或非 UTF-8 时返回 nil。
    static func descriptor(fileURL: URL,
                           source: AgentDescriptor.Source) -> AgentDescriptor? {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let meta = frontmatter(in: text)
        let fallback = fileURL.deletingPathExtension().lastPathComponent
        let name = nonEmpty(meta["name"]) ?? fallback
        let description = nonEmpty(meta["description"]) ?? ""
        return AgentDescriptor(name: name, description: description,
                               source: source, fileURL: fileURL)
    }

    /// 提取 YAML frontmatter 中的单行 name/description。
    ///
    /// 只做 agent 列表所需的轻量解析：首个 `---` 到下一个 `---` 之间的
    /// `key: value` 行；值两端的成对引号会被去掉。多行折叠值不展开，
    /// 未知键一律忽略。
    static func frontmatter(in text: String) -> [String: String] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        if let first = lines.first, first.contains("\u{FEFF}") {
            lines[0] = first.replacingOccurrences(of: "\u{FEFF}", with: "")
        }
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            return [:]
        }

        var result: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard key == "name" || key == "description" else { continue }
            var value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\""))
                || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }

    /// 去首尾空白；空值返回 nil。
    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
