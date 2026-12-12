import XCTest
@testable import MagicMount

/// The files that ship with the app: every text has a German translation with the same
/// placeholders, and Info.plist carries the release's identity.
final class ResourceTests: XCTestCase {
    private let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Resources")

    private func catalog(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: resources.appending(path: name))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(json["strings"] as? [String: Any])
    }

    private func placeholders(_ text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: "%(\\d+\\$)?(lld|ld|d|@|f|%)")
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { (text as NSString).substring(with: $0.range) }
            .map { $0.replacingOccurrences(of: #"\d+\$"#, with: "", options: .regularExpression) }.sorted()
    }

    func testEveryTextIsTranslated() throws {
        for name in ["Localizable.xcstrings", "InfoPlist.xcstrings"] {
            for (key, value) in try catalog(name) {
                let entry = value as? [String: Any] ?? [:]
                if entry["shouldTranslate"] as? Bool == false { continue }
                let german = (entry["localizations"] as? [String: Any])?["de"] as? [String: Any]
                if german?["variations"] != nil { continue }
                let unit = german?["stringUnit"] as? [String: Any]
                XCTAssertEqual(unit?["state"] as? String, "translated", "\(name): \(key)")
                let text = unit?["value"] as? String ?? ""
                XCTAssertFalse(text.isEmpty, "\(name): \(key)")
                if name == "Localizable.xcstrings" {
                    XCTAssertEqual(placeholders(text), placeholders(key), "placeholders differ: \(key)")
                }
            }
        }
    }

    func testInfoPlistIdentity() throws {
        let data = try Data(contentsOf: resources.appending(path: "Info.plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "systems.hug.magicmount")
        XCTAssertNotNil((info["CFBundleShortVersionString"] as? String)?.wholeMatch(of: #/\d+\.\d+\.\d+/#))
        XCTAssertNotNil((info["CFBundleVersion"] as? String)?.wholeMatch(of: #/[1-9]\d*/#))
        XCTAssertEqual(info["LSMinimumSystemVersion"] as? String, "14.0")
        XCTAssertEqual(info["LSUIElement"] as? Bool, true)
        XCTAssertNotNil(info["NSLocalNetworkUsageDescription"])
        XCTAssertEqual(Set(info["CFBundleLocalizations"] as? [String] ?? []), ["en", "de"])
        XCTAssertEqual(info["SUFeedURL"] as? String,
                       "https://github.com/hugsystems/magicmount/releases/latest/download/appcast.xml")
        let key = try XCTUnwrap(info["SUPublicEDKey"] as? String)
        XCTAssertEqual(Data(base64Encoded: key)?.count, 32, "SUPublicEDKey is an Ed25519 public key")
    }
}
