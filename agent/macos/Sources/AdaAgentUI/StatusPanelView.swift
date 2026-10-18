import SwiftUI
import AdaAgent

public struct StatusPanelView: View {
    @ObservedObject private var model: AgentViewModel

    public init(model: AgentViewModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ada Vinci Agent").font(.headline)
                Spacer()
                Text(model.machineName).font(.subheadline).foregroundStyle(.secondary)
            }

            if let error = model.configError {
                VStack(alignment: .leading, spacing: 6) {
                    Label("无法启动", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .textSelection(.enabled)
                    Text(model.configPath)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } else {
                statusRow("中转连接", StatusFormat.relayText(model.status.state), color: relayColor)
                statusRow("本地接入", StatusFormat.attachedText(model.status.attachedCount),
                          color: model.status.attachedCount > 0 ? .green : .secondary)
                statusRow("流量",
                          "↑ \(StatusFormat.bytes(model.status.bytesOut))  ↓ \(StatusFormat.bytes(model.status.bytesIn))",
                          color: .secondary)
            }

            Divider()
            Text("日志").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(model.logs.suffix(50).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            Divider()
            HStack {
                Button("重新加载配置") { model.reload() }
                Spacer()
                Button("退出") { model.quit() }
            }
        }
        .padding(14)
        .frame(width: 400, height: 480)
    }

    private func statusRow(_ title: String, _ value: String, color: Color) -> some View {
        HStack {
            Text(title).font(.callout)
            Spacer()
            Text(value).font(.callout.weight(.medium)).foregroundStyle(color)
        }
    }

    private var relayColor: Color {
        switch model.status.state {
        case .connected: .green
        case .connecting, .reconnecting: .orange
        case .stopped: .secondary
        }
    }
}
