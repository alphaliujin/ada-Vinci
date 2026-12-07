// MainWindowView.swift
// 主窗口根视图：NavigationSplitView（侧栏 + 聊天详情），并挂载权限 sheet。
//
// 职责（设计文档 §7.1）：
// - 标准 NavigationSplitView，侧栏约 260pt，详情为聊天视图；
// - 启动级错误（缺 token / 配置损坏）以顶部内联横幅常驻展示，不阻塞浏览；
// - 权限请求以 `.sheet(item:)` 呈现，选择后交给 AppState.resolvePermission；
// - 不自定义窗口 chrome，全部使用系统标准控件与材质。

import SwiftUI
import AdaControllerCore

/// 主窗口根视图。
public struct MainWindowView: View {
    @EnvironmentObject private var appState: AppState

    public init() {}

    public var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 232, ideal: 260, max: 320)
        } detail: {
            VStack(spacing: 0) {
                if let fatalError = appState.fatalError {
                    InlineBanner(kind: .error, text: fatalError)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                }
                ChatView(chat: appState.chatController)
            }
            .navigationTitle(appState.activeSession?.title ?? "ADA-controller")
            .frame(minWidth: 640, minHeight: 480)
        }
        .frame(minWidth: 960, minHeight: 620)
        // 权限询问：同一时刻至多一个（PermissionCoordinator 串行发布）。
        .sheet(item: $appState.permissionRequest) { request in
            PermissionSheetView(request: request) { choice in
                appState.resolvePermission(choice)
            }
        }
        // 删除会话确认：侧栏右键与聊天页工具栏共享同一数据源，只在此处呈现。
        .alert("删除会话？",
               isPresented: Binding(
                   get: { appState.sessionPendingDeletion != nil },
                   set: { presented in
                       if !presented { appState.sessionPendingDeletion = nil }
                   }),
               presenting: appState.sessionPendingDeletion) { session in
            Button("删除", role: .destructive) {
                Task { await appState.deleteSession(session) }
            }
            Button("取消", role: .cancel) {}
        } message: { session in
            Text("「\(session.title)」的聊天记录将从此 Mac 删除，无法恢复。")
        }
    }
}
