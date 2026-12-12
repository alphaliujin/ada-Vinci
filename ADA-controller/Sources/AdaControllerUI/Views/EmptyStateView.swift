// EmptyStateView.swift
// 无活动会话时的欢迎卡片（设计文档 §7.2 空态）：
// 标题、三条示例、机器在线状态。示例点击后由 ChatView 新建会话并填入输入框。

import SwiftUI
import AdaControllerCore

/// 聊天空态。
struct EmptyStateView: View {
    /// 被控机器状态（优先来自监控快照）。
    let machineStatuses: [MachineStatus]
    /// 点击示例：把示例文本填入输入框（ChatView 负责新建会话）。
    let onExample: (String) -> Void

    /// 示例随可用机器切换：没有配置机器时展示本机任务，避免引导用户
    /// 在本机会话里发起无法执行的远端操作。
    private var examples: [String] {
        if let firstMachine = machineStatuses.first?.label {
            return [
                "列出 \(firstMachine) 的进程",
                "读取远端日志",
                "检查磁盘占用",
            ]
        }
        return [
            "总结当前工作区",
            "解释项目结构",
            "检查本机磁盘占用",
        ]
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "sparkles")
                .font(.system(size: 40))
                .foregroundStyle(Color.accentColor)

            VStack(spacing: 6) {
                Text("欢迎使用 ADA-controller")
                    .font(.title2)
                    .bold()
                Text("用自然语言远程操作被控机器，也可以直接在本机工作。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 8) {
                Text("试试这些")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    ForEach(examples, id: \.self) { example in
                        Button {
                            onExample(example)
                        } label: {
                            Text(example)
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .help("新建对话并填入「\(example)」")
                    }
                }
            }

            if !machineStatuses.isEmpty {
                VStack(spacing: 6) {
                    Text("被控机器")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(machineStatuses, id: \.name) { status in
                        HStack(spacing: 6) {
                            StatusDot(color: status.state.tint, label: status.state.displayName)
                            Text(status.label)
                                .font(.callout)
                            Text(status.state.displayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("机器 \(status.label)，\(status.state.displayName)")
                    }
                }
            } else {
                Text("尚未配置被控机器；可先在本机使用，或在设置（⌘,）中添加机器。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(28)
        .frame(maxWidth: 620)
        .materialCard(cornerRadius: 14)
        .padding(.top, 40)
    }
}
