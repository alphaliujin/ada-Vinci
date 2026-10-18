import SwiftUI
import AdaLocalCore

public struct StatusPanelView: View {
    @ObservedObject private var model: LocalAppModel
    @State private var localPort = ""
    @State private var target = ""

    public init(model: LocalAppModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ada Vinci Local").font(.headline)
                Spacer()
                Button("刷新") { model.refreshMachines() }
            }
            if let error = model.configError {
                VStack(alignment: .leading, spacing: 6) {
                    Label("无法启动", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error).font(.caption).textSelection(.enabled)
                    Text("~/Library/Application Support/AdaLocal/config.json")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                if let error = model.runtimeError {
                    Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
                HStack {
                    Text("中继").font(.callout)
                    Spacer()
                    Text(LocalFormat.relay(model.relayStatus.state)).font(.callout.weight(.medium))
                }
                Divider()
                Text("机器").font(.caption).foregroundStyle(.secondary)
                ForEach(model.machines, id: \.name) { machine in
                    HStack {
                        Text(machine.name).font(.callout)
                        Spacer()
                        Text(LocalFormat.machineState(machine.state)).font(.caption)
                        Text("通道 \(machine.channels)").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text("端口转发").font(.caption).foregroundStyle(.secondary)
                ForEach(model.forwards, id: \.listenPort) { forward in
                    HStack {
                        Text(LocalFormat.forward(forward)).font(.caption).textSelection(.enabled)
                        Spacer()
                        Button("移除") { model.removeForward(port: forward.listenPort) }
                            .buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("本地端口", text: $localPort).frame(width: 80)
                    TextField("machine:remotePort", text: $target)
                    Button("添加") {
                        model.addForward(localPort: localPort, target: target)
                        localPort = ""
                        target = ""
                    }
                }
                Divider()
                Text("日志").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.logs.suffix(50).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(.caption2, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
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
        .frame(width: 440, height: 560)
    }
}
