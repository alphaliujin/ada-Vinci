import Foundation
import AdaProtocol

public actor MCPServer {
    private let channel: Channel
    private let registry: ToolRegistry
    private let writer: NDJSONWriter
    private let lineLimit: Int
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var waiter: CheckedContinuation<RPCRequest?, Never>?
    private var inputEnded = false
    /// 待办请求上限：读端不能无限缓存 tools/call，避免恶意/异常对端撑内存。
    private static let maxPendingRequests = 64

    public init(channel: Channel, registry: ToolRegistry, lineLimit: Int = maxLineBytes) {
        self.channel = channel
        self.registry = registry
        self.lineLimit = lineLimit
        self.writer = NDJSONWriter(channel: channel)
    }

    public func serve() async {
        var reader = NDJSONReader(channel: channel, limit: lineLimit)
        var requests: [RPCRequest] = []
        let worker = Task {
            while true {
                let req: RPCRequest?
                if !requests.isEmpty {
                    req = requests.removeFirst()
                } else {
                    if self.inputEnded { return }
                    req = await withCheckedContinuation { self.waiter = $0 }
                }
                guard let req else { return }
                await self.handle(req)
            }
        }

        while true {
            let line: Data
            do {
                guard let next = try await reader.readLine() else { break }
                line = next
            } catch NDJSONError.lineTooLong {
                // Go 对齐：scanner 错误（行超长/读取失败）回 -32700 后结束，
                // 由调用方关闭通道。
                await writer.sendObject(["jsonrpc": "2.0", "id": NSNull(),
                                         "error": ["code": -32700, "message": "行超长或读取失败"]])
                break
            } catch {
                break
            }
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["jsonrpc"] as? String == "2.0",
                  let method = object["method"] as? String else {
                await writer.sendObject(["jsonrpc": "2.0", "id": NSNull(),
                                         "error": ["code": -32700, "message": "解析失败"]])
                continue
            }
            let req = RPCRequest(id: object["id"], method: method,
                                 params: object["params"] as? [String: Any])
            if req.isNotification {
                await handleNotification(req)
                continue
            }
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: req)
            } else if requests.count >= Self.maxPendingRequests {
                await writer.sendObject(["jsonrpc": "2.0", "id": req.id ?? NSNull(),
                                         "error": ["code": -32603, "message": "请求队列已满"]])
            } else {
                requests.append(req)
            }
        }

        inputEnded = true
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: nil)
        }
        // 读端结束意味着通道已关闭/对端已断开：未完成的 tools/call 已无法
        // 送达响应，必须取消（ExecTool 的取消处理器会杀掉进程树），否则
        // runExec 与 serve() 会一直存活并强引用已死的 Session。
        for task in inFlight.values { task.cancel() }
        await worker.value
    }

    private func handle(_ req: RPCRequest) async {
        switch req.method {
        case "initialize":
            await writer.sendObject([
                "jsonrpc": "2.0", "id": req.id ?? NSNull(),
                "result": [
                    "protocolVersion": "2025-06-18",
                    "capabilities": ["tools": ["listChanged": false]],
                    "serverInfo": ["name": AgentName.value, "version": AgentVersion.value],
                ],
            ])
        case "ping":
            await writer.sendObject(["jsonrpc": "2.0", "id": req.id ?? NSNull(), "result": [:]])
        case "tools/list":
            let tools = registry.list.map { tool -> [String: Any] in
                let schema = (try? JSONSerialization.jsonObject(with: Data(tool.schemaJSON.utf8))) ?? [:]
                return ["name": tool.name, "description": tool.description, "inputSchema": schema]
            }
            await writer.sendObject(["jsonrpc": "2.0", "id": req.id ?? NSNull(),
                                     "result": ["tools": tools]])
        case "tools/call":
            guard let name = req.params?["name"] as? String,
                  let tool = registry.tool(named: name) else {
                await sendError(req, RPCError(code: -32602, message: "未知工具"))
                return
            }
            let argsObject = req.params?["arguments"] as? [String: Any] ?? [:]
            let args = (try? JSONSerialization.data(withJSONObject: argsObject)) ?? Data()
            let context = ToolContext(channel: channel, notifications: writer)
            let task = Task {
                do {
                    let result = try await tool.run(args, context)
                    await self.writer.sendObject(["jsonrpc": "2.0", "id": req.id ?? NSNull(), "result": result])
                } catch is CancellationError {
                    await self.sendError(req, RPCError(code: -32001, message: "exec 已取消，进程树已终止"))
                } catch let e as RPCError {
                    await self.sendError(req, e)
                } catch {
                    await self.sendError(req, RPCError(code: -32603, message: String(describing: error)))
                }
                self.inFlight.removeValue(forKey: req.idKey)
            }
            inFlight[req.idKey] = task
            await task.value
            // 任务自身也会清理；这里再删一次，防止极快任务在赋值前完成留下陈旧条目。
            inFlight.removeValue(forKey: req.idKey)
        default:
            await sendError(req, RPCError(code: -32601, message: "未知方法 \(req.method)"))
        }
    }

    private func handleNotification(_ req: RPCRequest) async {
        guard req.method == "notifications/cancelled",
              let requestID = req.params?["requestId"] else { return }
        inFlight["\(requestID)"]?.cancel()
    }

    private func sendError(_ req: RPCRequest, _ error: RPCError) async {
        await writer.sendObject([
            "jsonrpc": "2.0", "id": req.id ?? NSNull(),
            "error": ["code": error.code, "message": error.message],
        ])
    }
}
