// RelayStatusView.swift
// relay 状态弹层（侧栏状态卡的 popover 内容）。
//
// 展示（设计文档 §7.1）：状态点与文字、relay 地址、最近错误、累计流量、
// 快照更新时间，以及「重新连接」「立即刷新」两个动作。
// 只读取 AppState 的发布状态，不持有连接对象。

import SwiftUI
import AdaControllerCore

/// relay 状态详情弹层。
struct RelayStatusView: View {
    @EnvironmentObject private var appState: AppState

    private var state: RelayState {
        appState.snapshot?.relay.state ?? .stopped
    }

    private var snapshot: MonitorSnapshot? {
        appState.snapshot
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                StatusDot(color: state.tint, label: state.displayName)
                Text(state.displayName)
                    .font(.headline)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                detailRow("地址", appState.config.relayURL)
                detailRow("上行", Formatters.bytes(snapshot?.bytesOut ?? 0))
                detailRow("下行", Formatters.bytes(snapshot?.bytesIn ?? 0))
                detailRow("更新", snapshot.map { Formatters.relativeTime($0.updatedAt) } ?? "尚未刷新")
            }

            if let error = snapshot?.relay.lastError, !error.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("最近错误")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            Divider()

            HStack(spacing: 8) {
                Button("重新连接") {
                    appState.reconnectRelay()
                }
                Button("立即刷新") {
                    appState.refreshMachines()
                }
                Spacer()
            }
        }
        .padding(16)
    }

    /// 一行「标签 + 值」；值右对齐、可选中、过长省略中间。
    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}
