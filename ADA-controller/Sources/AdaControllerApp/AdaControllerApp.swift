// AdaControllerApp.swift
// ADA-controller 应用入口。
//
// 职责：创建 AppState（唯一事实来源）、装配主窗口根视图、设置窗口与菜单命令。
// 本文件只承载应用生命周期与场景装配，不包含业务逻辑：
// - MainWindowView 通过 environmentObject 获取 AppState；
// - Settings scene 呈现 SettingsView（一般 / 机器 / 高级），共用同一个 AppState，
//   菜单层 SettingsLink（⌘,）直接打开；
// - .task 在窗口出现时调用 AppState.start()（幂等）完成服务装配。

import SwiftUI
import AdaControllerUI

/// ADA-controller 的 App 入口。
@main
struct AdaControllerApp: App {
    /// 应用级状态；@StateObject 保证窗口重建时实例稳定。
    @StateObject private var appState: AppState

    /// 退出协调：有活动工作时先停止 claude 子进程，再允许退出。
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate: AppDelegate

    /// 在 App 初始化（主线程）时创建状态并完成启动装配（幂等）。
    /// 放在 init 而不是视图 .task 中，保证「窗口出现即已就绪」，
    /// 也避免启动装配对视图生命周期的依赖；同时把状态注入 AppDelegate。
    @MainActor
    init() {
        let state = AppState()
        _appState = StateObject(wrappedValue: state)
        appDelegate.appState = state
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

        // 标准设置窗口（⌘,）：共享同一个 AppState，配置变化即时反映到主窗口。
        Settings {
            SettingsView()
                .environmentObject(appState)
        }
    }
}
