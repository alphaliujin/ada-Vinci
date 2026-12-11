import XCTest
@testable import AdaControllerCore

final class MachineMergeTests: XCTestCase {
    func testDirectWinsOnNameCollision() {
        let relay = [MachineStatus(name: "win-pc", state: .online, channels: 0),
                     MachineStatus(name: "box", state: .online, channels: 0)]
        let direct = [MachineStatus(name: "win-pc", state: .offline, channels: 0)]
        let merged = MachineMerge.merging(relay: relay, direct: direct)
        XCTAssertEqual(merged.map(\.name), ["box", "win-pc"])
        XCTAssertEqual(merged.last?.state, .offline, "直连行优先")
    }

    func testPreservesOrderWithoutCollision() {
        let relay = [MachineStatus(name: "a", state: .online, channels: 0)]
        let direct = [MachineStatus(name: "d", state: .unknown, channels: 0)]
        XCTAssertEqual(MachineMerge.merging(relay: relay, direct: direct).map(\.name), ["a", "d"])
    }
}
