import XCTest
@testable import AdaProtocol
@testable import AdaAgent
import TestSupport

/// NDJSONReader 增量扫描的定向用例：长行按分块到达时字节级往返一致，
/// 行超限判定恰好在 limit+1 处生效，前导空行与分块合并不丢残余字节。
final class NDJSONReaderTests: XCTestCase {
    /// 建立一条裸数据通道：acceptor 收到 OPEN 后在独立任务里执行写入器。
    /// acceptor 会话必须由调用方持有到测试结束（Session 的 readLoop 以
    /// weak self 启动，会话提前释放会让 OPEN/后续帧无人路由、读端永久悬挂）。
    private func makeChannel(_ writer: @escaping (Channel) async -> Void) async throws -> (client: Session, server: Session, channel: Channel) {
        let (ta, tb) = await PipeTransport.pair()
        let server = Session(transport: tb, role: .acceptor) { ch, _ in
            Task { await writer(ch) }
        }
        let client = Session(transport: ta, role: .initiator, handler: nil)
        let ch = try await client.openChannel(Data())
        return (client, server, ch)
    }

    /// 64 KiB 以上的单行按 4 KiB 分块到达：跨越数十次 append 的增量扫描
    /// 必须与旧的全量扫描行为一致（字节级往返，且关闭后返回 nil）。
    func testLargeLineAcrossChunksRoundTrips() async throws {
        // 伪随机可打印 ASCII（不含 0x0a）：保证这 200 KiB 确实是“单行”。
        var line = Data()
        var state: UInt32 = 0x9E37_79B9
        for _ in 0..<(200 << 10) {
            state = state &* 1_664_525 &+ 1_013_904_223
            line.append(UInt8(0x20 + (state >> 24) % 0x5f))
        }
        let (client, server, ch) = try await makeChannel { peer in
            var rest = line + Data([0x0a])
            while !rest.isEmpty {
                let n = min(4096, rest.count)
                _ = try? await peer.write(rest.prefix(n))
                rest = rest.subdata(in: n..<rest.count)
            }
            await peer.close()
        }
        addTeardownBlock {
            await client.close()
            await server.close()
        }
        var reader = NDJSONReader(channel: ch)
        let got = try await reader.readLine()
        XCTAssertEqual(got, line)
        let eof = try await reader.readLine()
        XCTAssertNil(eof)
    }

    /// limit 字节整行（分块到达）可通过；limit+1 字节整行抛 lineTooLong。
    func testLineTooLongFiresExactlyAtLimitPlusOne() async throws {
        let limit = 64
        let (client, server, ch) = try await makeChannel { peer in
            // 恰好 limit 字节的整行，拆成两个分块。
            _ = try? await peer.write(Data(repeating: 0x61, count: 32))
            _ = try? await peer.write(Data(repeating: 0x61, count: 32) + Data([0x0a]))
            // limit+1 字节的整行。
            _ = try? await peer.write(Data(repeating: 0x62, count: limit + 1) + Data([0x0a]))
            await peer.close()
        }
        addTeardownBlock {
            await client.close()
            await server.close()
        }
        var reader = NDJSONReader(channel: ch, limit: limit)
        let exact = try await reader.readLine()
        XCTAssertEqual(exact, Data(repeating: 0x61, count: limit))
        do {
            _ = try await reader.readLine()
            XCTFail("limit+1 整行应抛 lineTooLong")
        } catch let error as NDJSONError {
            XCTAssertEqual(error, .lineTooLong)
        }
    }

    /// 无换行的超长缓冲（EOF 前）同样在 limit+1 处抛 lineTooLong。
    func testOverlongBufferWithoutNewlineThrows() async throws {
        let limit = 64
        let (client, server, ch) = try await makeChannel { peer in
            _ = try? await peer.write(Data(repeating: 0x63, count: limit + 1))
            await peer.close()
        }
        addTeardownBlock {
            await client.close()
            await server.close()
        }
        var reader = NDJSONReader(channel: ch, limit: limit)
        do {
            _ = try await reader.readLine()
            XCTFail("无换行超长缓冲应抛 lineTooLong")
        } catch let error as NDJSONError {
            XCTAssertEqual(error, .lineTooLong)
        }
    }

    /// 前导空行跳过与跨分块合并：空行不返回、残余字节不丢。
    func testLeadingEmptyLinesAndFragmentedMerge() async throws {
        let (client, server, ch) = try await makeChannel { peer in
            _ = try? await peer.write(Data([0x0a, 0x0a]))
            _ = try? await peer.write(Data("ab".utf8))
            _ = try? await peer.write(Data("cd".utf8) + Data([0x0a]))
            _ = try? await peer.write(Data("ef".utf8) + Data([0x0a]))
            await peer.close()
        }
        addTeardownBlock {
            await client.close()
            await server.close()
        }
        var reader = NDJSONReader(channel: ch, limit: 64)
        let first = try await reader.readLine()
        let second = try await reader.readLine()
        XCTAssertEqual(first, Data("abcd".utf8))
        XCTAssertEqual(second, Data("ef".utf8))
    }
}
