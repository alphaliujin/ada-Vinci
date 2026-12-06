// Support.swift
// AdaControllerCore 测试的公共支撑工具。
//
// 职责：
// - makeTempDir()：为每个测试创建独立的临时目录，避免用例之间互相污染；
// - withSupportOverride(_:_:)：在主体执行期间把 ADA_CONTROLLER_SUPPORT 指向
//   指定目录，结束后恢复原值；
// - withTimeout(_:_:)：给异步操作加有界超时，返回其结果或抛
//   TestTimeoutError.timedOut（供等待 AsyncStream 的测试使用，避免挂起）。
//
// 约定：AppPaths 每次访问都会读取 ADA_CONTROLLER_SUPPORT，因此测试既不会
// 读写真实的 ~/Library/Application Support/ADA-controller，也无需注入路径。
// 后续任务（会话存储、helper 配置等）可继续复用这些助手。

import Darwin
import Foundation

/// 异步操作超时时抛出的错误。
enum TestTimeoutError: Error, Equatable {
    case timedOut
}

/// 一次性结果盒：operation 与计时器竞速，只有第一个结果生效，后到者被忽略。
/// 与 MachineSession 中的 OneShotBox 同一思路，避免 withCheckedThrowingContinuation
/// 的双重 resume。
private final class TimeoutBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var continuation: CheckedContinuation<T, Error>?

    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resolve(_ result: Result<T, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// 在 timeout 内等待 operation 完成；超时抛 TestTimeoutError.timedOut。
///
/// 不能用 withThrowingTaskGroup 实现：group 退出作用域会等待所有子任务，
/// 若 operation 不响应取消（例如错误的等待方式），测试仍会永久挂起。
/// 这里用非结构化 Task 竞速，超时后只 cancel 输家、不等待其结束。
func withTimeout<T: Sendable>(
    _ timeout: Duration = .seconds(2),
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let box = TimeoutBox<T>()
    let worker = Task {
        do {
            box.resolve(.success(try await operation()))
        } catch {
            box.resolve(.failure(error))
        }
    }
    let timer = Task {
        try? await Task.sleep(for: timeout)
        guard !Task.isCancelled else { return }
        box.resolve(.failure(TestTimeoutError.timedOut))
    }
    defer {
        worker.cancel()
        timer.cancel()
    }
    return try await withCheckedThrowingContinuation { box.install($0) }
}

/// 轮询等待异步条件成立；超时后返回 false（调用方据此断言失败），不会永久挂起。
///
/// 条件闭包为 @Sendable 异步闭包，通常用于等待 actor 内部状态（如 pending 请求）
/// 发生变化。轮询间隔 2ms，默认上限 2 秒，足够覆盖本地 actor 调度。
@discardableResult
func waitUntil(timeout: Duration = .seconds(2),
               _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await condition()
}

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
