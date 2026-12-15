import AppKit
import XCTest
@testable import MagicMount

@MainActor
final class VolumeMenuTests: XCTestCase {
    func testExternalShareShowsDetailsAndWaitsForExplicitChoice() throws {
        let mount = try XCTUnwrap(Volumes.parse(from: "//SALES;anna@nas:8445/Team%20Data", on: "/Volumes/Team-1"))
        let anna = Credential(user: "SALES\\anna")
        let other = Credential(user: "LEGAL\\anna")
        var choices: [Credential?] = []
        let item = StatusMenu.externalShares([mount], credentials: [other, anna]) { selected, credential in
            XCTAssertEqual(selected, mount)
            choices.append(credential)
        }
        let entry = try XCTUnwrap(item.submenu?.items.first)
        XCTAssertTrue(entry.title.contains("nas:8445"))
        XCTAssertTrue(entry.title.contains("Team Data"))
        let details = try XCTUnwrap(entry.submenu)
        XCTAssertTrue(details.items.contains { $0.title.contains("SALES;anna") })
        XCTAssertTrue(details.items.contains { $0.title.contains("/Volumes/Team-1") })
        XCTAssertFalse(details.items.contains { $0.title.contains(other.user) })
        XCTAssertTrue(choices.isEmpty)

        let account = try XCTUnwrap(details.items.first { $0.title.contains(anna.user) } as? ActionItem)
        _ = account.perform(try XCTUnwrap(account.action))
        XCTAssertEqual(choices, [anna])
        let without = try XCTUnwrap(details.item(withTitle: String(localized: "Manage Without a Saved Account")) as? ActionItem)
        _ = without.perform(try XCTUnwrap(without.action))
        XCTAssertEqual(choices, [anna, nil])
    }
}
