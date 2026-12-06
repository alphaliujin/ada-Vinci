// AppDelegate.swift
// 应用退出协调：把「退出应用」与子进程收尾绑定。
//
// 默认行为下，退出时 claude 子进程（及其 ada-mcp、第二条 relay 连接）只会
// 在当前轮次结束后随 stdin EOF 退出——长时间远端工具调用会让退出后的进程
// 继续运行数分钟。用户点「退出」合理期待远端操作停止，因此这里在
// applicationShouldTerminate 中先执行 AppState.shutdown()（有界），完成后再
// 回复系统允许退出；无活动工作时直接退出，不引入任何延迟。

import AppKit
import AdaControllerUI

/// 应用级 AppDelegate：退出前收尾活动会话与 relay 监控。
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// 由 AdaControllerApp.init 注入；弱引用避免与 App 的 @StateObject 互相持有。
    weak var appState: AppState?

    /// 退出收尾是否已在进行：多次触发（连按 ⌘Q）时只启动一个任务、
    /// 只回复系统一次，避免重复 shutdown 与重复 reply。
    private var isTerminating = false

    /// 有活动工作时延迟退出（.terminateLater），等待 shutdown() 完成；
    /// 否则立即退出。shutdown 内部有界（会话 stop 最长约 7 秒）。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        guard let appState, appState.hasActiveWork else { return .terminateNow }
        isTerminating = true
        Task { @MainActor in
            await appState.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
