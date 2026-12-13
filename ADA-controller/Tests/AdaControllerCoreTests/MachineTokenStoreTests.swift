import Foundation
import XCTest
import AdaProtocol
@testable import AdaControllerCore

final class MachineTokenStoreTests: XCTestCase {
    private let tokenA = "A-0123456789abcdef"
    private let tokenB = "A-fedcba9876543210"
    private let tokenC = "A-0011223344556677"

    private func validTokens(_ count: Int) -> [String] {
        (0..<count).map { String(format: "A-%016x", $0) }
    }

    func testMissingAccountLoadsEmpty() throws {
        let store = InMemorySecretStore()
        XCTAssertEqual(try MachineTokenStore.load(from: store), [])
    }

    func testLoadForRepairReturnsOverLimitItems() throws {
        let store = InMemorySecretStore()
        let items = validTokens(257).map {
            ImportedMachineToken(id: UUID(), label: "token", token: $0)
        }
        try MachineTokenStore.save(items, to: store)

        XCTAssertThrowsError(try MachineTokenStore.load(from: store)) { error in
            XCTAssertEqual(error as? MachineTokenStoreError, .limit)
        }
        XCTAssertEqual(try MachineTokenStore.loadForRepair(from: store).count, 257,
                       "超限列表应可读出用于逐项移除，而不是只能整体覆盖")
    }

    func testSaveLoadRoundTrip() throws {
        let store = InMemorySecretStore()
        let items = [ImportedMachineToken(id: UUID(), label: "办公室", token: tokenA)]
        try MachineTokenStore.save(items, to: store)
        XCTAssertEqual(try MachineTokenStore.load(from: store), items)
        XCTAssertNotNil(try store.get(account: SecretAccounts.machineTokens))
    }

    func testImportTrimsAndDefaultsLabel() throws {
        let updated = try MachineTokenStore.importToken(
            "  \(tokenA)  ", label: "   ", into: [])
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated[0].token, tokenA)
        XCTAssertEqual(updated[0].label, "被控端 token")
    }

    func testImportKeepsLabelsAndUniqueIDs() throws {
        var items = try MachineTokenStore.importToken(tokenA, label: "办公室", into: [])
        items = try MachineTokenStore.importToken(tokenB, label: "机房", into: items)
        XCTAssertEqual(items.map(\.label), ["办公室", "机房"])
        XCTAssertNotEqual(items[0].id, items[1].id)
    }

    func testImportRejectsInvalidToken() throws {
        for raw in ["", "   ", "C-0123456789abcdef", "A-short"] {
            XCTAssertThrowsError(try MachineTokenStore.importToken(raw, label: "", into: [])) { error in
                XCTAssertEqual(error as? MachineTokenStoreError, .invalidToken)
                XCTAssertFalse(error.localizedDescription.contains(raw))
            }
        }
    }

    func testImportRejectsDuplicateHash() throws {
        let items = try MachineTokenStore.importToken(tokenA, label: "a", into: [])
        XCTAssertThrowsError(
            try MachineTokenStore.importToken(" \(tokenA) ", label: "b", into: items)
        ) { error in
            XCTAssertEqual(error as? MachineTokenStoreError, .duplicate)
        }
    }

    func testImportRejectsLimit() throws {
        var items: [ImportedMachineToken] = validTokens(MachineTokenScope.maxTokens).map {
            ImportedMachineToken(id: UUID(), label: "t", token: $0)
        }
        XCTAssertThrowsError(
            try MachineTokenStore.importToken(tokenC, label: "", into: items)
        ) { error in
            XCTAssertEqual(error as? MachineTokenStoreError, .limit)
        }
        items.removeLast()
        XCTAssertNoThrow(try MachineTokenStore.importToken(tokenC, label: "", into: items))
    }

    func testRemoveByID() throws {
        let a = ImportedMachineToken(id: UUID(), label: "a", token: tokenA)
        let b = ImportedMachineToken(id: UUID(), label: "b", token: tokenB)
        XCTAssertEqual(MachineTokenStore.remove(id: a.id, from: [a, b]), [b])
        XCTAssertEqual(MachineTokenStore.remove(id: UUID(), from: [a, b]), [a, b])
    }

    func testHashesDedupeAndTrim() {
        let items = [
            ImportedMachineToken(id: UUID(), label: "a", token: tokenA),
            ImportedMachineToken(id: UUID(), label: "b", token: " \(tokenA) "),
            ImportedMachineToken(id: UUID(), label: "c", token: tokenB),
        ]
        XCTAssertEqual(MachineTokenStore.hashes(items),
                       MachineTokenScope.hashes([tokenA, tokenB]))
    }

    func testLoadRejectsCorruptJSON() throws {
        let store = InMemorySecretStore()
        try store.set("not-json", account: SecretAccounts.machineTokens)
        XCTAssertThrowsError(try MachineTokenStore.load(from: store)) { error in
            XCTAssertEqual(error as? MachineTokenStoreError, .corrupt)
        }
    }

    func testLoadRejectsInvalidToken() throws {
        let store = InMemorySecretStore()
        let bad = [ImportedMachineToken(id: UUID(), label: "x", token: "bad")]
        try MachineTokenStore.save(bad, to: store)
        XCTAssertThrowsError(try MachineTokenStore.load(from: store)) { error in
            XCTAssertEqual(error as? MachineTokenStoreError, .corrupt)
        }
    }

    func testLoadRejectsOverLimit() throws {
        let store = InMemorySecretStore()
        let items = validTokens(MachineTokenScope.maxTokens + 1).map {
            ImportedMachineToken(id: UUID(), label: "t", token: $0)
        }
        try MachineTokenStore.save(items, to: store)
        XCTAssertThrowsError(try MachineTokenStore.load(from: store)) { error in
            XCTAssertEqual(error as? MachineTokenStoreError, .limit)
        }
    }
}
