// SessionBindingTests.swift
// 会话绑定解析的契约测试。
//
// 覆盖：
// - 纯直连会话不需要 relay token，也不产生 relay 名字；
// - 混合会话仍要求 relay token；
// - 本机会话不加载 helper；
// - 旧转录（无 directBindings）按 relay 机器处理；
// - 已删除的直连 UUID 不得解析为同名 relay 或同名新直连主机。

import Foundation
import XCTest
@testable import AdaControllerCore

final class SessionBindingTests: XCTestCase {

    // MARK: - 支撑

    private func machine(_ name: String, id: UUID = UUID()) -> DirectMachine {
        DirectMachine(id: id, name: name, host: "\(name).example")
    }

    private func session(bound: [String],
                         directBindings: [String: UUID] = [:]) -> ChatSession {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        return ChatSession(title: "测试", createdAt: now, updatedAt: now,
                           messages: [], boundMachines: bound,
                           directBindings: directBindings)
    }

    // MARK: - 用例

    func testDirectOnlyNeedsNoRelayToken() throws {
        let id = UUID()
        let config = AppConfig(directMachines: [machine("vps", id: id)])
        let binding = try SessionBinding.resolve(
            session: session(bound: ["vps"], directBindings: ["vps": id]),
            config: config)

        XCTAssertEqual(binding.relayNames, [])
        XCTAssertEqual(binding.directIDs, [id])
        XCTAssertFalse(binding.requiresRelayToken, "纯直连会话不得要求 relay token")
        XCTAssertTrue(binding.allowsRemoteTools)
    }

    func testMixedBindingRequiresRelayToken() throws {
        let id = UUID()
        let config = AppConfig(machines: ["win-pc"],
                               directMachines: [machine("vps", id: id)])
        let binding = try SessionBinding.resolve(
            session: session(bound: ["win-pc", "vps"],
                             directBindings: ["vps": id]),
            config: config)

        XCTAssertEqual(binding.relayNames, ["win-pc"])
        XCTAssertEqual(binding.directIDs, [id])
        XCTAssertTrue(binding.requiresRelayToken)
        XCTAssertTrue(binding.allowsRemoteTools)
    }

    func testLocalSessionStartsNoHelper() throws {
        let binding = try SessionBinding.resolve(session: session(bound: []),
                                                 config: AppConfig())
        XCTAssertEqual(binding.relayNames, [])
        XCTAssertEqual(binding.directIDs, [])
        XCTAssertFalse(binding.requiresRelayToken)
        XCTAssertFalse(binding.allowsRemoteTools, "本机会话不得加载远端工具")
    }

    func testLegacyBindingRemainsRelay() throws {
        let config = AppConfig(machines: ["win-pc"])
        let binding = try SessionBinding.resolve(
            session: session(bound: ["win-pc"]), config: config)
        XCTAssertEqual(binding.relayNames, ["win-pc"])
        XCTAssertEqual(binding.directIDs, [])
        XCTAssertTrue(binding.requiresRelayToken)
    }

    /// 旧转录/手动构造的绑定没有直连 UUID 时，按当前配置判断路径：
    /// 同名机器是直连 → 走直连；否则走中继。
    func testNameOnlyBindingUsesCurrentMachineType() throws {
        let directID = UUID()
        let config = AppConfig(machines: ["win-pc"],
                               directMachines: [machine("vps", id: directID)])
        let binding = try SessionBinding.resolve(
            session: session(bound: ["win-pc", "vps"]), config: config)

        XCTAssertEqual(binding.relayNames, ["win-pc"])
        XCTAssertEqual(binding.directIDs, [directID])
        XCTAssertTrue(binding.requiresRelayToken)
    }

    func testNameOnlyDirectBindingNeedsNoRelayToken() throws {
        let directID = UUID()
        let config = AppConfig(directMachines: [machine("vps", id: directID)])
        let binding = try SessionBinding.resolve(
            session: session(bound: ["vps"]), config: config)

        XCTAssertEqual(binding.relayNames, [])
        XCTAssertEqual(binding.directIDs, [directID])
        XCTAssertFalse(binding.requiresRelayToken)
    }

    func testDeletedDirectIDCannotResolveToEitherSameNamedHost() throws {
        let oldID = UUID()
        // 同名的新直连主机与同名 relay 机器同时存在，制造“可误连”的反例。
        let config = AppConfig(machines: ["vps"],
                               directMachines: [machine("vps")])

        XCTAssertThrowsError(try SessionBinding.resolve(
            session: session(bound: ["vps"], directBindings: ["vps": oldID]),
            config: config)) { error in
            guard let bindingError = error as? SessionBindingError,
                  case .missingDirectMachine(let name, let id) = bindingError else {
                return XCTFail("应抛出 missingDirectMachine，实际：\(error)")
            }
            XCTAssertEqual(name, "vps")
            XCTAssertEqual(id, oldID)
        }
    }

    func testBindingsForUnboundNamesAreIgnored() throws {
        let strayID = UUID()
        let config = AppConfig(directMachines: [machine("vps", id: strayID)])
        let binding = try SessionBinding.resolve(
            session: session(bound: ["win-pc"], directBindings: ["vps": strayID]),
            config: AppConfig(machines: ["win-pc"]))
        XCTAssertEqual(binding.relayNames, ["win-pc"])
        XCTAssertEqual(binding.directIDs, [],
                       "未出现在 boundMachines 中的映射不得生效")
    }
}
