// MainWindowView.swift
// 主窗口根视图：NavigationSplitView（侧栏 + 聊天详情），并挂载权限 sheet。
//
// 职责（设计文档 §7.1）：
// - 标准 NavigationSplitView，侧栏约 260pt，详情为聊天视图；
// - 启动级错误（缺 token / 配置损坏）以顶部内联横幅常驻展示，不阻塞浏览；
// - 权限请求以 `.sheet(item:)` 呈现，选择后交给 AppState.resolvePermission；
// - 直连审批 sheet 由 `ChatDetail` 呈现（观察 ChatController，批准后立即关闭）；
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
                ChatDetail(chat: appState.chatController)
            }
            .navigationTitle(appState.activeSession?.title ?? "ADA-controller")
            .navigationSubtitle(bindingSubtitle)
            .frame(minWidth: 640, minHeight: 480)
            // 新建会话的主机选择：挂在详情视图上，与权限 sheet 分属不同视图，
            // 避免同一视图挂多个 sheet 时的呈现冲突。
            .sheet(isPresented: $appState.isNewChatPickerPresented) {
                NewChatSheet()
                    .environmentObject(appState)
            }
        }
        .frame(minWidth: 960, minHeight: 620)
        // 权限询问：同一时刻至多一个（PermissionCoordinator 串行发布）。
        .sheet(item: $appState.permissionRequest) { request in
            PermissionSheetView(request: request,
                                onChoice: { choice in
                                    appState.resolvePermission(choice)
                                },
                                agentName: appState.chatController.agentDisplayName)
                .id(request.id)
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

    /// 详情标题旁的会话绑定说明：本机 / 绑定主机列表。
    private var bindingSubtitle: String {
        guard let session = appState.activeSession else { return "" }
        if session.isLocalSession { return "本机会话" }
        return "绑定主机：" + appState.bindingDisplayText(session.boundMachines)
    }
}

/// 聊天详情容器：直连审批状态属于 ChatController，sheet 必须挂在观察它的视图里；
/// 否则「允许 / 拒绝」把请求置 nil 后，sheet 要等下一次 AppState 刷新才消失。
private struct ChatDetail: View {
    @ObservedObject var chat: ChatController

    var body: some View {
        ChatView(chat: chat)
            .sheet(item: Binding(
                get: { chat.directActionRequest },
                set: { request in
                    if request == nil { chat.dismissDirectActionPrompt() }
                })) { request in
                DirectActionApprovalSheet(
                    request: request,
                    onAllow: { chat.approveDirectAction(requestID: request.id) },
                    onDeny: { chat.denyDirectAction(requestID: request.id) })
            }
    }
}
