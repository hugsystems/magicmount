import XCTest
@testable import MagicMount

final class ServerTests: XCTestCase {
    func testAcceptsCommonAddressForms() {
        for text in ["pc1", "smb://pc1", "//pc1/", "\\\\pc1", " smb://anna@pc1 "] {
            let address = ServerAddress(text)
            XCTAssertEqual(address?.host, "pc1", text)
            XCTAssertEqual(address?.path, "", text)
        }
        XCTAssertEqual(ServerAddress("\\\\pc1\\Media\\Movies")?.path, "Media/Movies")
        XCTAssertEqual(ServerAddress("smb://pc1:445")?.port, 445)
        XCTAssertEqual(ServerAddress("afp://nas")?.scheme, "afp")
        XCTAssertEqual(ServerAddress("192.0.2.10")?.host, "192.0.2.10")
    }

    func testRejectsBrokenAddresses() {
        XCTAssertNil(ServerAddress(""))
        XCTAssertNil(ServerAddress("smb://"))
        XCTAssertNil(ServerAddress("pc1:abc"))
        XCTAssertNil(ServerAddress("a:b<>"), "not an IPv6 address")
        XCTAssertNil(ServerAddress("na<s"))
        XCTAssertNotNil(ServerAddress("fe80::1%en0"))
        XCTAssertNil(ServerAddress("nas:-1"))
        XCTAssertNil(ServerAddress("nas:0"))
        XCTAssertNil(ServerAddress("nas:65536"))
        XCTAssertEqual(ServerAddress("nas:65535")?.title, "nas:65535")
        XCTAssertEqual(ServerAddress("NAS:445")?.key, ServerAddress("nas")?.key)
    }

    func testIPv6Addresses() {
        let bare = ServerAddress("fd7a:115c:a1e0::1")
        XCTAssertEqual(bare?.host, "fd7a:115c:a1e0::1")
        XCTAssertNil(bare?.port)
        XCTAssertEqual(bare?.url(share: "C")?.absoluteString, "smb://[fd7a:115c:a1e0::1]/C")
        let bracketed = ServerAddress("smb://[fd7a::1]:8445/Media")
        XCTAssertEqual(bracketed?.host, "fd7a::1")
        XCTAssertEqual(bracketed?.port, 8445)
        XCTAssertEqual(bracketed?.path, "Media")
        XCTAssertEqual(bracketed?.title, "[fd7a::1]:8445")
        XCTAssertEqual(ServerAddress("[fd7a::1]")?.host, "fd7a::1")
        XCTAssertEqual(ServerAddress("[FD7A::1]:445")?.key, ServerAddress("fd7a::1")?.key)
        XCTAssertNil(ServerAddress("[fd7a::1"))
        XCTAssertNil(ServerAddress("[fd7a::1]x"))
        XCTAssertNil(ServerAddress("[]"))

        var server = Server()
        server.address = "smb://[fd7a::1]:8445"
        server.normalize()
        XCTAssertEqual(server.address, "[fd7a::1]:8445")

        let mount = Volumes.parse(from: "//anna@[fd7a::1]/Media", on: "/Volumes/Media")
        XCTAssertEqual(mount?.host, "fd7a::1")
        XCTAssertEqual(Volumes.mountPoint(for: URL(string: "smb://[fd7a::1]/Media")!, in: [mount!])?.path, "/Volumes/Media")
    }

    func testShareURL() {
        let address = ServerAddress("pc1:445")!
        XCTAssertEqual(address.url(share: "My Share")?.absoluteString, "smb://pc1:445/My%20Share")
        XCTAssertNil(address.url(share: ""))
    }

    func testMergeAddsNewSharesOnlyWhenWanted() {
        var server = Server(address: "pc1", chosen: ["A"], known: ["A", "B"])
        server.usesAllShares = false
        server.merge(found: ["a", "B", "C"])
        XCTAssertEqual(server.chosen, ["A"], "only chosen shares are used")
        XCTAssertEqual(server.known, ["A", "B", "C"])

        server.setUsesAll(true, names: server.known)
        server.merge(found: ["A", "B", "C", "D"])
        XCTAssertEqual(server.chosen, ["A", "B", "C", "D"])
    }

    func testMergeDropsSharesTheServerNoLongerLists() {
        var server = Server(address: "pc1")
        server.merge(found: ["A", "B"])
        server.setChosen(true, share: "Hidden$")
        server.known.append("Hidden$")
        server.merge(found: ["A", "C"])
        XCTAssertEqual(server.chosen, ["A", "Hidden$", "C"])
        XCTAssertFalse(Server.list(server.known, contains: "B"))
        XCTAssertTrue(server.isChosen("Hidden$"), "shares added by name never show in a listing")

        server.merge(found: [])
        XCTAssertTrue(server.isChosen("A"), "an empty listing removes nothing")

        server.usesAllShares = false
        server.merge(found: ["C"])
        XCTAssertTrue(server.isChosen("A"), "without \"use all\" nothing is dropped")
    }

    func testParsesSmbutilOutput() {
        let output = """
        Share                                           Type    Comments
        -------------------------------
        ADMIN$                                          Disk    Remote Admin
        C                                               Disk
        My Share                                        Disk    Movies
        Backup Disk                                     Disk
        My Printer                                      Disk    Disk for prints
        Printer1                                        Printer
        IPC$                                            Pipe    Remote IPC

        5 shares listed
        """
        XCTAssertEqual(Discovery.parse(output), ["C", "My Share", "Backup Disk", "My Printer"])
    }

    func testCredentialUserForms() {
        XCTAssertEqual(Credential(user: "NAS\\anna").smbutilUser, "NAS;anna")
        XCTAssertEqual(Credential(user: "anna@example.com").smbutilUser, "example.com;anna")
        XCTAssertEqual(Credential(user: " anna ").smbutilUser, "anna")
    }


    func testNormalizeTakesShareFromPastedAddress() {
        var server = Server(address: " smb://pc1/Media ")
        server.normalize()
        XCTAssertEqual(server.address, "pc1")
        XCTAssertEqual(server.chosen, ["Media"])

        var windows = Server(address: "\\\\nas:4450\\Movies")
        windows.normalize()
        XCTAssertEqual(windows.address, "nas:4450")
        XCTAssertEqual(windows.parsedAddress?.url(share: "Movies")?.absoluteString, "smb://nas:4450/Movies")
    }

    func testParsesMountTable() {
        let mount = Volumes.parse(from: "//anna@PC1/Media", on: "/Volumes/Media")
        XCTAssertEqual(mount?.host, "pc1")
        XCTAssertEqual(mount?.path, "media")
        XCTAssertEqual(Volumes.mountPoint(for: URL(string: "smb://pc1/Media")!, in: [mount!])?.path, "/Volumes/Media")
        XCTAssertEqual(Volumes.parse(from: "//GUEST:@nas/My%20Share", on: "/Volumes/x")?.path, "my share")
        XCTAssertNil(Volumes.parse(from: "map auto_home", on: "/System/Volumes/Data/home"))
    }

    func testGuestOnlyWithoutUser() throws {
        var server = Server(address: "nas")
        server.usesGuest = true
        XCTAssertTrue(server.signsInAsGuest)
        server.credentialID = UUID()
        XCTAssertFalse(server.signsInAsGuest)

        let old = #"[{"id":"6F9A1F2E-0C59-4C5E-9E0B-2B1E2C3D4E5F","address":"pc1"}]"#
        XCTAssertEqual(try JSONDecoder().decode([Server].self, from: Data(old.utf8)).first?.usesGuest, false)
    }

    func testBackoffGrowsAndStops() {
        XCTAssertEqual(Backoff.delay(failures: 0), 0)
        XCTAssertEqual(Backoff.delay(failures: 1), 30)
        XCTAssertEqual(Backoff.delay(failures: 2), 60)
        XCTAssertEqual(Backoff.delay(failures: 5), 480)
        XCTAssertEqual(Backoff.delay(failures: 50), 900)
    }

    func testPartialDataDecodesWithDefaults() throws {
        let json = #"[{"address":"pc1","chosen":["C"],"unknown":1}]"#
        let server = try XCTUnwrap(try JSONDecoder().decode([Server].self, from: Data(json.utf8)).first)
        XCTAssertEqual(server.chosen, ["C"])
        XCTAssertTrue(server.usesAllShares)
        XCTAssertTrue(server.connectsAutomatically("C"))
        let user = #"[{"user":"anna@ad.example.com"}]"#
        XCTAssertEqual(try JSONDecoder().decode([Credential].self, from: Data(user.utf8)).first?.smbutilUser, "ad.example.com;anna")
    }

    func testCompleteness() {
        XCTAssertFalse(Credential(user: "anna").isComplete(password: "", hasSavedPassword: false))
        XCTAssertTrue(Credential(user: "anna").isComplete(password: "x", hasSavedPassword: false))
        XCTAssertTrue(Credential(user: "anna").isComplete(password: "", hasSavedPassword: true))
        XCTAssertFalse(Credential(user: "anna").isComplete(password: "", hasSavedPassword: false))
        XCTAssertFalse(Credential(user: " ").isComplete(password: "x", hasSavedPassword: false))
    }
}
