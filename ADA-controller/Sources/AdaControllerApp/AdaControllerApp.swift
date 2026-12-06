// AdaControllerApp.swift
// ADA-controller 应用入口。
//
// 职责：创建 AppState（唯一事实来源）、装配主窗口根视图与菜单命令。
// 本文件只承载应用生命周期与场景装配，不包含业务逻辑：
// - MainWindowView 通过 environmentObject 获取 AppState；
// - .task 在窗口出现时调用 AppState.start()（幂等）完成服务装配；
// - Settings scene 由后续任务（设置页）补充，命令层的 SettingsLink 已就位。

import SwiftUI
import AdaControllerUI

/// ADA-controller 的 App 入口。
@main
struct AdaControllerApp: App {
    /// 应用级状态；@StateObject 保证窗口重建时实例稳定。
    @StateObject private var appState: AppState

    /// 在 App 初始化（主线程）时创建状态并完成启动装配（幂等）。
    /// 放在 init 而不是视图 .task 中，保证「窗口出现即已就绪」，
    /// 也避免启动装配对视图生命周期的依赖。
    @MainActor
    init() {
        let state = AppState()
        _appState = StateObject(wrappedValue: state)
        state.start()
    }

    var body: some Scene {
        WindowGroup {
            MainWindowView()
                .environmentObject(appState)
        }
        .commands {
            AppCommands(appState: appState)
        }
    }
}
