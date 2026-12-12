import XCTest
@testable import MagicMount

final class HealthTests: XCTestCase {
    func testTwoMissesAreAHiccupThreeAreLost() {
        var tracker = LossTracker()
        let id = UUID()
        XCTAssertFalse(tracker.record(answered: false, for: id))
        XCTAssertFalse(tracker.record(answered: false, for: id))
        XCTAssertTrue(tracker.record(answered: false, for: id))
        XCTAssertFalse(tracker.record(answered: false, for: id), "lost is reported once")
    }

    func testAnswerResetsMisses() {
        var tracker = LossTracker()
        let id = UUID()
        XCTAssertFalse(tracker.record(answered: false, for: id))
        XCTAssertFalse(tracker.record(answered: false, for: id))
        XCTAssertFalse(tracker.record(answered: true, for: id))
        XCTAssertFalse(tracker.record(answered: false, for: id))
        XCTAssertFalse(tracker.record(answered: false, for: id))
        XCTAssertTrue(tracker.record(answered: false, for: id))
    }

    func testSameNetworkReportedAgainIsNoChange() {
        XCTAssertEqual(NetworkKey.make(satisfied: true, interfaces: ["en0", "en0", "utun4"]),
                       NetworkKey.make(satisfied: true, interfaces: ["utun4", "en0"]))
        XCTAssertNotEqual(NetworkKey.make(satisfied: true, interfaces: ["en0"]),
                          NetworkKey.make(satisfied: true, interfaces: ["en0", "utun4"]))
        XCTAssertNotEqual(NetworkKey.make(satisfied: false, interfaces: ["en0"]),
                          NetworkKey.make(satisfied: true, interfaces: ["en0"]))
    }
}
