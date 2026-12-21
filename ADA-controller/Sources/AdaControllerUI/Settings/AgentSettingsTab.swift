// AgentSettingsTab.swift
// 设置「智能体」页：选择后台 Claude 会话使用的自定义 agent（CLI --agent）。
//
// 交互约定：
// - 列表扫描 ~/.claude/agents 与工作区 .claude/agents，只读取每个 .md
//   frontmatter 的 name/description，不展示提示词正文；
// - 只改草稿，点「保存」后写入 config.json；下一次新建/恢复会话生效，
//   已在运行的会话不受影响（CLI 没有会话内切换 agent 的控制协议）；
// - 同名 agent 工作区优先；当前配置的 agent 不在扫描结果中时保留原值，
//   并在下拉中标注「未找到定义」，避免静默改掉用户配置；
// - 隔离模式（不继承用户配置）不会加载用户级 agent，选中用户级时给出警示。

import SwiftUI
import AdaControllerCore

/// 设置「智能体」页。
struct AgentSettingsTab: View {
    @Binding var draft: SettingsDraft

    /// 最近一次扫描结果；进入页面、刷新或修改工作目录时重扫。
    @State private var agents: [AgentDescriptor] = []
    /// Hermes CLI 自动检测结果文案。
    @State private var hermesDetectionText: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                defaultAgentGroup
                hermesCLIGroup
                selectionGroup
                discoveryGroup
            }
            .padding(.vertical, 4)
        }
        .onAppear { refresh() }
        .onChange(of: draft.workspacePath) { _, _ in refresh() }
    }

    // MARK: - 默认智能体与 Hermes CLI

    private var defaultAgentGroup: some View {
        GroupBox("默认智能体") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("默认智能体", selection: $draft.defaultAgent) {
                    ForEach(AgentKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 240)
                .accessibilityIdentifier("default-agent-picker")
                Text("新建会话时默认选中的智能体；只影响新建会话的初始选择，已有会话保持不变。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var hermesCLIGroup: some View {
        GroupBox("Hermes CLI") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    TextField("hermes-acp 可执行文件路径（留空自动发现）",
                              text: $draft.hermesBinaryPath)
                        .accessibilityIdentifier("hermes-binary-path")
                    Button("自动检测") {
                        Task { await detectHermes() }
                    }
                    .accessibilityIdentifier("hermes-detect-button")
                }
                if let hermesDetectionText {
                    Text(hermesDetectionText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Text("Hermes 会话通过本机 hermes-acp（ACP stdio 服务）驱动；留空时依次查找 "
                     + "PATH、~/.local/bin 与 Hermes Agent.app 内置路径。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    @MainActor
    private func detectHermes() async {
        let locator = HermesBinaryLocator()
        guard let url = await locator.locate(explicitPath: nil) else {
            hermesDetectionText = "未找到 hermes-acp：请安装 Hermes Agent，或手动填写路径。"
            return
        }
        draft.hermesBinaryPath = url.path
        if let version = await locator.version(at: url) {
            hermesDetectionText = "已找到：\(url.path)（\(version)）"
        } else {
            hermesDetectionText = "已找到：\(url.path)（版本未知）"
        }
    }

    // MARK: - 选择

    private var selectionGroup: some View {
        GroupBox("Claude 自定义 agent") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Picker("", selection: $draft.agent) {
                        Text("默认（不指定 agent）").tag(String?.none)
                        ForEach(agents) { agent in
                            Text(agent.name).tag(String?.some(agent.name))
                        }
                        // 保留当前配置但未扫描到的名称，避免下拉框空白或静默重置。
                        if let current = draft.agent,
                           !agents.contains(where: { $0.name == current }) {
                            Text("\(current)（未找到定义）").tag(String?.some(current))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320)

                    Button("刷新列表") {
                        refresh()
                    }
                    .help("重新扫描用户级与工作区 agents 目录")
                    Spacer()
                }

                if let selected = selectedAgent {
                    Text(selected.description.isEmpty
                         ? "该 agent 没有提供说明。" : selected.description)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("来源：\(sourceLabel(selected.source))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !draft.inheritUserSettings && selected.source == .user {
                        Label("当前为隔离模式（不继承用户配置），用户级 agent 不会加载；"
                              + "请选择工作区 agent，或回到「一般」页开启继承用户配置。",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } else if let current = draft.agent {
                    Label("当前配置的 agent「\(current)」未在可扫描目录中找到；"
                          + "保存后仍会原样传给 CLI，请确认该定义存在。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text("未指定 agent：使用 Claude Code 的默认智能体（或用户配置中的 agent）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }

    // MARK: - 扫描位置与说明

    private var discoveryGroup: some View {
        GroupBox("扫描位置") {
            VStack(alignment: .leading, spacing: 6) {
                pathRow(label: "用户级", path: AgentCatalog.userAgentsDirectory.path)
                pathRow(label: "工作区",
                        path: AgentCatalog.projectAgentsDirectory(for: workspaceURL).path)
                Divider()
                Text("所选 agent 写入 config.json 的 agent 字段，并在新会话启动时以 --agent "
                     + "传给 Claude CLI；已在进行的会话不受影响。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("agent 定义是 .md 文件，当前只读取 frontmatter 的 name 与 description；"
                     + "同名时工作区定义优先。修改定义后点「刷新列表」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if agents.isEmpty {
                    Text("扫描结果为空：请确认上述目录中存在带 frontmatter 的 .md agent 定义。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(6)
        }
    }

    private func pathRow(label: String, path: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            Text(path)
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(2)
        }
    }

    // MARK: - 数据

    /// 草稿工作目录（与 ChatController 的解析规则一致：空 → AppPaths 默认目录）。
    private var workspaceURL: URL {
        let trimmed = draft.workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AppPaths.workspaceURL : URL(fileURLWithPath: trimmed)
    }

    private var selectedAgent: AgentDescriptor? {
        guard let name = draft.agent else { return nil }
        return agents.first { $0.name == name }
    }

    private func sourceLabel(_ source: AgentDescriptor.Source) -> String {
        switch source {
        case .user:
            return "用户级（~/.claude/agents）"
        case .project:
            return "工作区（.claude/agents）"
        }
    }

    private func refresh() {
        agents = AgentCatalog.agents(workspaceURL: workspaceURL)
    }
}
