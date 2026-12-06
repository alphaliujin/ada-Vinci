// MainWindowView.swift
// AdaControllerUI 层的主窗口占位视图。
//
// 职责：作为应用主窗口的根视图。骨架阶段只渲染一行标题，用于验证
// App → UI 层的依赖与工程可构建性；真实的主窗口布局（侧栏、聊天、
// 工具卡片、权限 sheet 等）在后续任务中逐步替换。

import SwiftUI

/// 主窗口根视图（占位）。
/// 以 public 暴露，供 AdaControllerApp 目标跨模块引用。
public struct MainWindowView: View {
    public init() {}

    public var body: some View {
        Text("ADA-controller")
            .font(.largeTitle)
            .frame(minWidth: 800, minHeight: 520)
    }
}
