// AgentModelsTests.swift
// AgentKind、ChatSession 与 AppConfig 的多智能体字段契约测试。

import Foundation
import XCTest
@testable import AdaControllerCore

final class AgentModelsTests: XCTestCase {

    func testAgentKindRawValuesAndDisplay() {
        XCTAssertEqual(AgentKind.allCases, [.claude, .hermes])
        XCTAssertEqual(AgentKind.claude.displayName, "Claude")
        XCTAssertEqual(AgentKind.hermes.displayName, "Hermes")
        XCTAssertEqual(AgentKind.claude.logSource, "claude")
        XCTAssertEqual(AgentKind.hermes.logSource, "hermes")
    }

    func testChatSessionRoundTripPreservesAgentFields() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let session = ChatSession(id: UUID(),
                                  claudeSessionID: nil,
                                  title: "t",
                                  createdAt: now,
                                  updatedAt: now,
                                  messages: [],
                                  agentKind: .hermes,
                                  hermesSessionID: "h-1")
        let data = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(ChatSession.self, from: data)
        XCTAssertEqual(decoded, session)
        XCTAssertEqual(decoded.agentKind, .hermes)
        XCTAssertEqual(decoded.hermesSessionID, "h-1")
    }

    func testLegacySessionJSONDefaultsToClaude() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let session = ChatSession(id: UUID(),
                                  title: "legacy",
                                  createdAt: now,
                                  updatedAt: now,
                                  messages: [])
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        object.removeValue(forKey: "agentKind")
        object.removeValue(forKey: "hermesSessionID")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(ChatSession.self, from: legacy)
        XCTAssertEqual(decoded.agentKind, .claude)
        XCTAssertNil(decoded.hermesSessionID)
        XCTAssertEqual(decoded.id, session.id)
        XCTAssertEqual(decoded.title, "legacy")
    }

    func testAppConfigRoundTripAndDefaults() throws {
        let defaults = AppConfig()
        XCTAssertEqual(defaults.defaultAgent, .claude)
        XCTAssertNil(defaults.hermesBinaryPath)

        var config = AppConfig()
        config.defaultAgent = .hermes
        config.hermesBinaryPath = "/opt/hermes-acp"
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        XCTAssertEqual(decoded.defaultAgent, .hermes)
        XCTAssertEqual(decoded.hermesBinaryPath, "/opt/hermes-acp")
        XCTAssertEqual(decoded, config)

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "defaultAgent")
        object.removeValue(forKey: "hermesBinaryPath")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let legacyDecoded = try JSONDecoder().decode(AppConfig.self, from: legacy)
        XCTAssertEqual(legacyDecoded.defaultAgent, .claude)
        XCTAssertNil(legacyDecoded.hermesBinaryPath)
    }
}
