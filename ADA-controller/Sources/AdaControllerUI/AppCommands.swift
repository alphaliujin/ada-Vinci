// AppCommands.swift
// 应用菜单命令（设计文档 §7.4 键盘约定）：
// - ⌘N 新建对话（替换系统「新建」项）；
// - ⌘, 设置（SettingsLink；Settings scene 由后续任务提供）；
// - 「对话」菜单：停止生成（⌘.，中断当前轮次）、终止任务（⇧⌘.，同中断）、
//   刷新机器（⌘R）。
//
// 命令只调用 AppState 的公开动作，不直接触碰服务。

import SwiftUI

/// 主菜单命令集合。
public struct AppCommands: Commands {
    private let appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("新建对话") {
                appState.requestNewChat()
            }
            .keyboardShortcut("n", modifiers: .command)
        }

        CommandGroup(replacing: .appSettings) {
            SettingsLink {
                Text("设置…")
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        CommandMenu("对话") {
            Button("停止生成") {
                appState.stopTurn()
            }
            .keyboardShortcut(".", modifiers: .command)

            Button("终止任务") {
                appState.stopTurn()
            }
            .keyboardShortcut(".", modifiers: [.command, .shift])

            Button("刷新机器") {
                appState.refreshMachines()
            }
            .keyboardShortcut("r", modifiers: .command)
        }
    }
}
