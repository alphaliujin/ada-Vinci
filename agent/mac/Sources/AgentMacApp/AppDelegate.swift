import AppKit
import AgentMacUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var activity: NSObjectProtocol?
    private var instanceLock: InstanceLock?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单实例：两个实例持同一机器 token 注册会通过 relay 的「重连顶替」
        // 互相踢下线，客户端通道反复断开。锁创建失败（如目录只读）只记日志，
        // 不阻塞启动——单实例保护是尽力而为。
        guard acquireInstanceLock() else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "agent-mac 已在运行"
            alert.informativeText = "同一台机器只应运行一个 agent 实例；"
                + "两个实例会通过 relay 的重连顶替互相踢下线。"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        NSApp.setActivationPolicy(.accessory)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated],
            reason: "维持 relay 长连接与心跳（禁用 App Nap）")
    }

    func applicationWillTerminate(_ notification: Notification) {
        instanceLock?.release()
        instanceLock = nil
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    private func acquireInstanceLock() -> Bool {
        let directory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("agent-mac", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        do {
            instanceLock = try InstanceLock.acquire(
                path: directory.appendingPathComponent("agent-mac.lock").path)
            return true
        } catch InstanceLockError.alreadyRunning {
            return false
        } catch {
            NSLog("agent-mac: 无法创建单实例锁: \(error)")
            return true
        }
    }
}
