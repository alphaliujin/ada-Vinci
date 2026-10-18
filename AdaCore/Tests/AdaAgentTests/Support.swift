import Foundation
import XCTest
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

/// 建立一对会话：acceptor 侧跑 MCPServer，返回客户端会话与其 exec 通道。
func makeMCPChannel(registry: ToolRegistry) async throws -> (Session, Channel) {
    let (ta, tb) = await PipeTransport.pair()
    let server = Session(transport: tb, role: .acceptor) { ch, _ in
        Task { await MCPServer(channel: ch, registry: registry).serve() }
    }
    let client = Session(transport: ta, role: .initiator, handler: nil)
    let ch = try await client.openChannel(Data(#"{"type":"exec"}"#.utf8))
    _ = server
    return (client, ch)
}

/// 跨调用保留残余字节的 NDJSON 行读取器。
/// 一个通道 chunk 里可能合并多行（例如流式通知与最终响应），
/// 每行都必须按顺序读出，不能丢弃第一个换行之后的字节。
final class ChannelLineReader {
    private var buffer = Data()
    private let channel: Channel

    init(_ channel: Channel) {
        self.channel = channel
    }

    func readLine() async throws -> [String: Any] {
        while true {
            if let index = buffer.firstIndex(of: 0x0a) {
                let line = Data(buffer[..<index])
                buffer.removeSubrange(...index)
                if line.isEmpty { continue }
                return try JSONSerialization.jsonObject(with: line) as! [String: Any]
            }
            guard let chunk = try await channel.read() else { throw ChannelError.closedPipe }
            buffer.append(chunk)
        }
    }
}

/// 便捷版单行读取：不跨调用保留残余字节，仅在确定一条消息独占一个读取周期时使用。
func readJSONLine(_ ch: Channel) async throws -> [String: Any] {
    try await ChannelLineReader(ch).readLine()
}

func sendJSON(_ ch: Channel, _ object: [String: Any]) async throws {
    try await ch.write(try JSONSerialization.data(withJSONObject: object) + Data([0x0a]))
}

/// 读取直到收到带 id 的响应（result 或 error 均可）。
func readUntilResponse(_ reader: ChannelLineReader) async throws -> [String: Any] {
    while true {
        let message = try await reader.readLine()
        if message["id"] != nil { return message }
    }
}

func sendRequest(_ ch: Channel, _ object: [String: Any]) async throws {
    try await sendJSON(ch, object)
}

func execRegistry(_ options: ExecOptions = ExecOptions()) -> ToolRegistry {
    var registry = ToolRegistry()
    registerExecTools(&registry, options: options)
    return registry
}

func makeExecRegistry(_ options: ExecOptions = ExecOptions()) -> ToolRegistry {
    execRegistry(options)
}
