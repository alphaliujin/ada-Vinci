import SwiftUI
import AgentMac
import AdaProtocol

public struct StatusPanelView: View {
    @ObservedObject private var model: AgentViewModel

    public init(model: AgentViewModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("agent-mac").font(.headline)
                Spacer()
                Text(model.machineName).font(.subheadline).foregroundStyle(.secondary)
                Text("版本 \(AgentVersion.value)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            if let error = model.configError {
                VStack(alignment: .leading, spacing: 6) {
                    Label("无法启动", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .textSelection(.enabled)
                }
            } else {
                if let runtimeError = model.runtimeError {
                    errorBanner("连接失败", runtimeError)
                } else if let lastError = model.status.lastError {
                    errorBanner("最后错误", lastError)
                }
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
                    ForEach(Array(model.logs.suffix(50).enumerated()), id: \.offset) { _, entry in
                        Text(StatusFormat.logLine(entry))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(logColor(entry.level))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            Divider()
            Text(model.configPath)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Button("重新加载配置") { model.reload() }
                    .disabled(model.isReloading)
                    .help(model.isReloading ? "正在重启 agent…" : "停止并重启 agent，读取最新配置")
                if model.isReloading {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button("退出") { model.quit() }
            }
        }
        .padding(14)
        .frame(width: 400, height: 520)
    }

    private func statusRow(_ title: String, _ value: String, color: Color) -> some View {
        HStack {
            Text(title).font(.callout)
            Spacer()
            Text(value).font(.callout.weight(.medium)).foregroundStyle(color)
        }
    }

    private func errorBanner(_ title: String, _ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }

    private func logColor(_ level: LogLevel) -> Color {
        switch level {
        case .info: .secondary
        case .warn: .orange
        case .error: .red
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
