import AppKit
import AdaLocalCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated],
            reason: "维持 relay 长连接与端口转发（禁用 App Nap）")
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 终止路径（⌘Q/AppleScript/面板退出）未必等得到 async daemon.stop()：
        // 同步清掉本进程拥有的 socket 文件，避免遗留。
        UnixListener.cleanupOwnedPath(LocalPaths.socketPath)
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }
}
