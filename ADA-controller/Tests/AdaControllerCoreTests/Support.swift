// Support.swift
// AdaControllerCore 测试的公共支撑工具。
//
// 职责：
// - makeTempDir()：为每个测试创建独立的临时目录，避免用例之间互相污染；
// - withSupportOverride(_:_:)：在主体执行期间把 ADA_CONTROLLER_SUPPORT 指向
//   指定目录，结束后恢复原值。
//
// 约定：AppPaths 每次访问都会读取 ADA_CONTROLLER_SUPPORT，因此测试既不会
// 读写真实的 ~/Library/Application Support/ADA-controller，也无需注入路径。
// 后续任务（会话存储、helper 配置等）可继续复用这两个助手。

import Darwin
import Foundation

/// 环境变量名：覆盖 AppPaths.supportDirectory 的根目录（测试与手动运行用）。
private let supportOverrideKey = "ADA_CONTROLLER_SUPPORT"

/// 创建一个唯一的临时目录并返回其 URL。
/// 调用方负责在用例结束时删除（建议用 defer + FileManager.removeItem）。
func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ada-controller-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// 在 body 执行期间把环境变量 ADA_CONTROLLER_SUPPORT 设为 url.path，
/// 结束后恢复为原值（原先不存在则删除该变量）。
/// 由于 AppPaths 每次访问都重新读取环境变量，body 内的 AppPaths.* 都会落在
/// 临时目录中。
func withSupportOverride(_ url: URL, _ body: () throws -> Void) rethrows {
    let previous = getenv(supportOverrideKey).flatMap { String(validatingUTF8: $0) }
    setenv(supportOverrideKey, url.path, 1)
    defer {
        if let previous = previous {
            setenv(supportOverrideKey, previous, 1)
        } else {
            unsetenv(supportOverrideKey)
        }
    }
    try body()
}
