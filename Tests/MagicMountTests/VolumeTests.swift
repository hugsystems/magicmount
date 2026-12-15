import XCTest
@testable import MagicMount

final class VolumeTests: XCTestCase {
    private let point = URL(fileURLWithPath: "/Volumes/Media", isDirectory: true)

    func testExistingVolumeIsNeverANewMount() {
        XCTAssertFalse(Mounter.Result(code: EEXIST, mountPoint: point).succeeded)
        XCTAssertFalse(Mounter.Result(code: EEXIST, mountPoint: nil).succeeded)
        XCTAssertTrue(Mounter.Result(code: 0, mountPoint: point).succeeded)
    }

    func testLookupKeepsPortsAndSubfoldersSeparate() throws {
        let mount = try XCTUnwrap(Volumes.parse(from: "//user@[fd7a::1]:8445/Media/Photos", on: point.path))
        let exact = try XCTUnwrap(URL(string: "smb://[FD7A::1]:8445/media/photos"))
        XCTAssertEqual(Volumes.mountPoint(for: exact, in: [mount])?.path, point.path)
        for other in ["[fd7a::1]/Media/Photos", "[fd7a::1]:445/Media/Photos",
                      "[fd7a::1]:8445/Media", "[fd7a::2]:8445/Media/Photos"] {
            let url = try XCTUnwrap(URL(string: "smb://" + other))
            XCTAssertNil(Volumes.mountPoint(for: url, in: [mount]), other)
        }
    }

    func testFinderSourcePreservesCaseAndStripsPassword() throws {
        let mount = try XCTUnwrap(Volumes.parse(from: "//A%20B%40example.org:secret@NAS:1445/My%20Share/Folder",
                                                on: "/Volumes/My Share-1"))
        XCTAssertEqual(mount.host, "nas")
        XCTAssertEqual(mount.port, 1445)
        XCTAssertEqual(mount.user, "A B@example.org")
        XCTAssertEqual(mount.share, "My Share/Folder")
        XCTAssertEqual(mount.mountPoint.path, "/Volumes/My Share-1")
        XCTAssertEqual(Volumes.parse(from: "//GUEST:@nas/Test", on: point.path)?.user, "GUEST")
        let unknown = try XCTUnwrap(Volumes.parse(from: "//nas/Test", on: point.path))
        XCTAssertNil(unknown.port)
        XCTAssertNil(unknown.user)
    }

    func testInvalidSourceNeverFallsBackToAnotherTarget() {
        for source in ["//nas:/Data", "//nas:0/Data", "//nas:65536/Data", "//nas:x/Data", "//[::1]x/Data",
                       "//nas/", "//nas/%FF", "//nas/Part%00", "//nas/../Data", "//nas//Data", "//nas/%2FData"] {
            XCTAssertNil(Volumes.parse(from: source, on: point.path), source)
        }
    }

    func testUnknownAndGuestIdentitiesAreNotInterchangeable() throws {
        let url = try XCTUnwrap(URL(string: "smb://nas/Media"))
        let unknown = try XCTUnwrap(Volumes.parse(from: "//nas/Media", on: point.path))
        let named = try XCTUnwrap(Volumes.parse(from: "//anna@nas/Media", on: point.path))
        let guest = try XCTUnwrap(Volumes.parse(from: "//GUEST:@nas/Media", on: point.path))
        let anna = Credential(user: "Anna")
        for mount in [unknown, named, guest] {
            XCTAssertTrue(mount.sameTarget(url))
            XCTAssertFalse(mount.matches(url, credential: nil, guest: false))
        }
        XCTAssertFalse(unknown.matches(url, credential: anna, guest: false))
        XCTAssertFalse(unknown.matches(url, credential: nil, guest: true))
        XCTAssertFalse(named.matches(url, credential: nil, guest: true))
        XCTAssertTrue(named.matches(url, credential: anna, guest: false))
        XCTAssertFalse(guest.matches(url, credential: Credential(user: "guest"), guest: false))
        XCTAssertFalse(guest.matches(url, credential: anna, guest: true))
        XCTAssertTrue(guest.matches(url, credential: nil, guest: true))
    }

    func testDomainIsPartOfTheIdentityInAllSMBSpellings() throws {
        let url = try XCTUnwrap(URL(string: "smb://nas:8445/Media"))
        let otherPort = try XCTUnwrap(URL(string: "smb://nas/Media"))
        for user in ["SALES;anna", "SALES%5Canna", "anna%40sales"] {
            let mount = try XCTUnwrap(Volumes.parse(from: "//\(user)@nas:8445/Media", on: point.path))
            let account = Credential(user: "Sales\\Anna")
            XCTAssertTrue(mount.matches(url, credential: account, guest: false), user)
            XCTAssertTrue(mount.matches(url, credential: Credential(user: "Anna@sales"), guest: false), user)
            XCTAssertFalse(mount.matches(otherPort, credential: account, guest: false))
            for other in ["anna", "SALES\\bea", "LEGAL\\anna", "anna@sales.example.org"] {
                XCTAssertFalse(mount.matches(url, credential: Credential(user: other), guest: false), other)
            }
        }
    }

    func testKerberosUsesTheBoundPrincipalIncludingItsRealm() throws {
        let url = try XCTUnwrap(URL(string: "smb://nas/Media"))
        var account = Credential(kind: .kerberos, user: "alias@example.org")
        account.bind("anna@AD.EXAMPLE.ORG")
        for user in ["AD.EXAMPLE.ORG;Anna", "anna%40ad.example.org"] {
            let mount = try XCTUnwrap(Volumes.parse(from: "//\(user)@nas/Media", on: point.path))
            XCTAssertTrue(mount.matches(url, credential: account, guest: false), user)
        }
        for user in ["anna", "AD;anna", "other.example.org;anna", "alias%40example.org", "AD.EXAMPLE.ORG;bea"] {
            let mount = try XCTUnwrap(Volumes.parse(from: "//\(user)@nas/Media", on: point.path))
            XCTAssertFalse(mount.matches(url, credential: account, guest: false), user)
        }
    }

    func testDiscoveryIncludesNonstandardPortWithAndWithoutUser() throws {
        let v6 = try XCTUnwrap(ServerAddress("[fd7a::1]:8445"))
        XCTAssertEqual(Discovery.target(on: v6, user: "SALES;anna"), "//SALES;anna@[fd7a::1]:8445")
        XCTAssertEqual(Discovery.target(on: v6, user: nil), "//[fd7a::1]:8445")
        let host = try XCTUnwrap(ServerAddress("nas:1445"))
        XCTAssertEqual(Discovery.target(on: host, user: "anna"), "//anna@nas:1445")
        let bare = try XCTUnwrap(ServerAddress("fd7a::1"))
        XCTAssertEqual(Discovery.target(on: bare, user: nil), "//[fd7a::1]")
    }

    func testDiscoveryUserCannotChangeServerOrPort() throws {
        let address = try XCTUnwrap(ServerAddress("nas:8445"))
        XCTAssertEqual(Discovery.target(on: address, user: "SALES;a/b@other:445"),
                       "//SALES;a%2Fb%40other%3A445@nas:8445")
    }

    func testExplicitDefaultPortUsesSameSMBTargetButKeepsOriginalPort() throws {
        let mount = try XCTUnwrap(Volumes.parse(from: "//anna@nas:445/Media", on: point.path))
        XCTAssertEqual(mount.port, 445)
        XCTAssertTrue(mount.sameTarget(try XCTUnwrap(URL(string: "smb://nas/Media"))))
        XCTAssertFalse(mount.sameTarget(try XCTUnwrap(URL(string: "afp://nas/Media"))))
        XCTAssertFalse(mount.sameTarget(try XCTUnwrap(URL(string: "smb://nas:8445/Media"))))
    }

    func testBusyVolumeIsLeftMountedWithoutRetry() {
        let saved = errno
        defer { errno = saved }
        var attempts: [Int32] = []
        let result = SafeUnmount.run(point) { path, flags in
            XCTAssertEqual(path, self.point.path)
            attempts.append(flags)
            errno = EBUSY
            return -1
        }
        XCTAssertEqual(result, EBUSY)
        XCTAssertEqual(attempts, [0])
    }
}
