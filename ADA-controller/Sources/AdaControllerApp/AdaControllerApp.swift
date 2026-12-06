// AdaControllerApp.swift
// ADA-controller 应用入口。
//
// 职责：创建唯一的 SwiftUI 应用场景，把主窗口内容交给 AdaControllerUI 层的
// MainWindowView。本文件只负责应用生命周期与场景装配，不承载业务逻辑；
// 后续任务在此处挂接 AppState、AppCommands 与设置窗口。

import SwiftUI
import AdaControllerUI

/// ADA-controller 的 App 入口。
/// 骨架阶段仅展示占位主窗口；具体窗口、菜单与状态注入在后续任务中补齐。
@main
struct AdaControllerApp: App {
    var body: some Scene {
        WindowGroup {
            MainWindowView()
        }
    }
}
