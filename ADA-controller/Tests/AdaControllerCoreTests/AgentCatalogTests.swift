// AgentCatalogTests.swift
// AgentCatalog 的契约测试。
//
// 覆盖：
// - 只扫描 .md 文件；frontmatter 的 name/description 解析（去引号），
//   name 缺失时回落文件名、description 缺失时为空串；
// - 同名 agent 由工作区定义覆盖用户级定义；
// - 目录缺失、非 UTF-8 文件被容忍，不影响其他结果；
// - 结果按名称不区分大小写排序。
//
// 约定：所有夹具写入临时目录，绝不读取真实 ~/.claude。

import Foundation
import XCTest
@testable import AdaControllerCore

final class AgentCatalogTests: XCTestCase {

    // MARK: - 测试支撑

    /// 在指定目录写入文本夹具并返回文件 URL。
    @discardableResult
    private func write(_ contents: String, to directory: URL, name: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try Data(contents.utf8).write(to: url)
        return url
    }

    // MARK: - 扫描与优先级

    func testDiscoversAgentsAndProjectDefinitionOverridesUser() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let userDir = root.appendingPathComponent("user-agents", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let projectDir = AgentCatalog.projectAgentsDirectory(for: workspace)

        try write("""
        ---
        name: reviewer
        description: 用户级代码审查
        tools: [Read]
        ---
        用户级提示词正文
        """, to: userDir, name: "reviewer.md")
        try write("""
        ---
        name: helper
        description: "处理日常任务"
        ---
        """, to: userDir, name: "helper.md")
        // 非 .md 文件与隐藏文件不参与扫描。
        try write("not an agent", to: userDir, name: "notes.txt")

        try write("""
        ---
        name: reviewer
        description: 工作区代码审查
        ---
        """, to: projectDir, name: "reviewer.md")

        let agents = AgentCatalog.agents(workspaceURL: workspace, userDirectory: userDir)
        XCTAssertEqual(agents.map(\.name), ["helper", "reviewer"])
        XCTAssertEqual(agents[0].description, "处理日常任务",
                       "成对引号应从 description 中去掉")
        let reviewer = try XCTUnwrap(agents.first { $0.name == "reviewer" })
        XCTAssertEqual(reviewer.source, .project,
                       "同名 agent 应保留工作区定义")
        XCTAssertEqual(reviewer.description, "工作区代码审查")
        XCTAssertEqual(reviewer.fileURL.lastPathComponent, "reviewer.md")
    }

    // MARK: - 宽容解析

    func testMissingMetadataAndUnreadableFilesAreTolerated() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let userDir = root.appendingPathComponent("user-agents", isDirectory: true)

        // 没有 frontmatter：名称回落为文件名，说明为空。
        try write("只有正文，没有 frontmatter", to: userDir, name: "no-meta.md")
        // 非 UTF-8：跳过，不影响其他 agent。
        let badURL = userDir.appendingPathComponent("bad.md")
        try Data([0xFF, 0xFE, 0x00]).write(to: badURL)
        // description 中的冒号属于值本身。
        try write("""
        ---
        name: quoted
        description: "处理 a: b 的情况"
        ---
        """, to: userDir, name: "quoted.md")

        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let agents = AgentCatalog.agents(workspaceURL: workspace, userDirectory: userDir)
        XCTAssertEqual(agents.map(\.name), ["no-meta", "quoted"])
        XCTAssertEqual(agents[0].description, "")
        XCTAssertEqual(agents[1].description, "处理 a: b 的情况")
    }

    func testMissingDirectoriesYieldEmptyList() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = AgentCatalog.agents(
            workspaceURL: root.appendingPathComponent("missing-workspace"),
            userDirectory: root.appendingPathComponent("missing-user"))
        XCTAssertEqual(agents, [], "目录不存在时应返回空列表且不创建目录")
    }
}
