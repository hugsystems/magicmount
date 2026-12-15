import XCTest
@testable import MagicMount

final class EditorConfigTests: XCTestCase {
    func testADExportsRequireVersionTwoEvenAfterEditingEntries() throws {
        var entry = ConfigFile.Entry(address: "files.example.org")
        entry.signIn = .user
        entry.user = "alex@example.org"
        var file = ConfigFile(servers: [entry])
        XCTAssertEqual(try ConfigFile.read(file.data()).version, 1)
        file.servers?[0].activeDirectory = true
        let exported = file.data()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 2)
        XCTAssertEqual(try ConfigFile.read(exported).servers, file.servers)
    }

    func testProfileFormatAndFutureVersions() throws {
        XCTAssertEqual(try ConfigFile.read(Data(#"{"version":3}"#.utf8)).version, 3)
        XCTAssertThrowsError(try ConfigFile.read(Data(#"{"version":4}"#.utf8))) { error in
            guard case ConfigFile.ReadError.newerVersion = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testLegacyDisconnectOptionIsIgnoredAndNeverExported() throws {
        let data = Data(#"{"settings":{"disconnectWhenLost":true,"disconnectOnQuit":false}}"#.utf8)
        let file = try ConfigFile.read(data)
        XCTAssertEqual(file.settings?.disconnectOnQuit, false)
        XCTAssertFalse(String(decoding: file.data(), as: UTF8.self).contains("disconnectWhenLost"))
    }

    func testInvalidatingSearchDiscardsPreviewAndRejectsLateResults() {
        let server = Server(address: "files")
        let input = EditorSearch.Input(address: server.address, credential: nil, guest: false, password: nil)
        var search = EditorSearch()
        XCTAssertNil(search.request)
        let first = search.begin(input)
        search.invalidate()
        let next = search.begin(input)
        search.finish(first, server: server, result: .success(["Old"]))
        XCTAssertEqual(search.request, next)
        XCTAssertNil(search.preview)
        search.finish(next, server: server, result: .success(["Team"]))
        XCTAssertEqual(search.preview?.chosen, ["Team"])
        search.invalidate()
        XCTAssertNil(search.preview)
        XCTAssertNil(search.request)
        let last = search.begin(input)
        search.finish(last, server: server, result: .failure(.signIn))
        XCTAssertNotNil(search.error)
        search.invalidate()
        XCTAssertNil(search.error)
    }

    func testSearchInputIncludesTargetAccountAndDraftFields() {
        let user = Credential(user: "alex")
        let input = EditorSearch.Input(address: "files", credential: user, guest: false, password: "a")
        func changed(_ edit: (inout EditorSearch.Input) -> Void) -> Bool {
            var copy = input
            edit(&copy)
            return copy != input
        }
        XCTAssertTrue(changed { $0.address = "other" })
        XCTAssertTrue(changed { $0.guest = true })
        XCTAssertTrue(changed { $0.credential?.id = UUID() })
        XCTAssertTrue(changed { $0.credential?.user = "sam" })
        XCTAssertTrue(changed { $0.credential?.isActiveDirectory = true })
        XCTAssertTrue(changed { $0.credential?.domainController = "dc" })
        XCTAssertTrue(changed { $0.password = "b" })
    }

    func testADWarnsAboutIPsAndShortNamesOnly() {
        let ad = Credential(kind: .kerberos, user: "alex@example.org")
        for host in ["192.0.2.1:445", "smb://[2001:db8::1]/Team", "files"] {
            XCTAssertTrue(EditorSearch.warnsAboutHost(Server(address: host), credential: ad))
            XCTAssertFalse(EditorSearch.warnsAboutHost(Server(address: host), credential: Credential()))
        }
        XCTAssertFalse(EditorSearch.warnsAboutHost(Server(address: "files.example.org:445"), credential: ad))
        XCTAssertFalse(EditorSearch.warnsAboutHost(Server(), credential: ad))
    }

    @MainActor
    func testOnlyDifferentValidTicketPrincipalIsShown() {
        let user = Credential(kind: .kerberos, user: "alex@example.org")
        let now = Date()
        var state = TicketManager.State()
        XCTAssertNil(state.differentPrincipal(for: user, now: now))
        state.ticket = KerberosTicket(principal: "Alex@EXAMPLE.ORG", expires: now.addingTimeInterval(60))
        XCTAssertNil(state.differentPrincipal(for: user, now: now))
        state.ticket = KerberosTicket(principal: "alex@AD.EXAMPLE.ORG", expires: now.addingTimeInterval(60))
        XCTAssertEqual(state.differentPrincipal(for: user, now: now), "alex@AD.EXAMPLE.ORG")
        XCTAssertNil(state.differentPrincipal(for: user, now: now.addingTimeInterval(60)))
    }
}
