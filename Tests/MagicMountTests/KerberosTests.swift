import XCTest
@testable import MagicMount

final class KerberosTests: XCTestCase {
    func testDomainUsesSystemDiscoveryWithoutPinningController() throws {
        var ad = Credential(kind: .kerberos, user: "alex@example.com", domainController: "ad.example.com")
        ad.useDomain = true
        XCTAssertEqual(ad.enterprisePrincipal, "alex@example.com@AD.EXAMPLE.COM")
        XCTAssertEqual(ad.kdcArguments, [])
        ad.bind("a123@AD.EXAMPLE.COM")
        let copy = try JSONDecoder().decode(Credential.self, from: JSONEncoder().encode(ad))
        XCTAssertEqual(copy.effectivePrincipal, "a123@AD.EXAMPLE.COM")
        XCTAssertEqual(copy.kdcArguments, [])
        ad.useDomain = false
        XCTAssertEqual(ad.effectivePrincipal, "alex@EXAMPLE.COM")
        ad.domainController = "dc01.ad.example.com"
        XCTAssertEqual(ad.kdcArguments, ["--kdc-hostname=dc01.ad.example.com"])
        ad.domainController = ""
        XCTAssertEqual(ad.kdcArguments, [])
        XCTAssertEqual(ad.enterprisePrincipal, "alex@example.com@EXAMPLE.COM")
        ad.useDomain = true
        ad.domainController = "192.0.2.1"
        XCTAssertFalse(ad.isComplete(password: "fixture", hasSavedPassword: false))
    }

    func testEnterpriseAliasUsesControllerSubdomain() {
        var ad = Credential(kind: .kerberos, user: "alex@example.com", domainController: "dc01.ad.example.com")
        XCTAssertEqual(ad.enterprisePrincipal, "alex@example.com@AD.EXAMPLE.COM")
        XCTAssertEqual(ad.principal, "alex@EXAMPLE.COM")
        for host in ["dc01", "192.0.2.1", "dc01.notexample.com", ""] {
            ad.domainController = host
            XCTAssertEqual(ad.enterprisePrincipal, "alex@example.com@EXAMPLE.COM")
        }
    }

    func testADRequiresDomain() throws {
        let user = try JSONDecoder().decode(Credential.self, from: Data(#"{"user":"alex","kind":"kerberos"}"#.utf8))
        XCTAssertFalse(user.isComplete(password: "", hasSavedPassword: true))
    }
    func testDefaultsAndOptOut() throws {
        let plain = try JSONDecoder().decode(Credential.self, from: Data(#"{"user":"alex"}"#.utf8))
        XCTAssertFalse(plain.isActiveDirectory)
        XCTAssertTrue(plain.renewsTicket)
        var ad = Credential(kind: .kerberos, user: "alex@ad.example.com", domainController: "dc01.example.com")
        ad.renewsTicket = false
        XCTAssertEqual(try JSONDecoder().decode(Credential.self, from: JSONEncoder().encode(ad)), ad)
        XCTAssertEqual(ad.enterprisePrincipal, "alex@ad.example.com@AD.EXAMPLE.COM")
        XCTAssertTrue(ad.isComplete(password: "", hasSavedPassword: true))
        ad.domainController = "--config=invalid"
        XCTAssertFalse(ad.isComplete(password: "", hasSavedPassword: true))
    }

    func testAliasIsBoundToOneLoginAndCache() throws {
        var user = Credential(kind: .kerberos, user: "alex@example.com", domainController: "dc.ad.example.com")
        let data = Data(#"{"cache":"API:123","principal":"a123@AD.EXAMPLE.COM"}"#.utf8)
        XCTAssertNil(Kerberos.cachePrincipal(data, expected: "API:456"))
        let name = try XCTUnwrap(Kerberos.cachePrincipal(data, expected: "API:123"))
        XCTAssertFalse(user.matches(ticketPrincipal: name))
        user.bind(name)
        XCTAssertTrue(user.matches(ticketPrincipal: name))
        XCTAssertFalse(user.matches(ticketPrincipal: "alex@EXAMPLE.COM"))
        XCTAssertFalse(user.matches(ticketPrincipal: "a123@OTHER.EXAMPLE.COM"))
        let restored = try JSONDecoder().decode(Credential.self, from: JSONEncoder().encode(user))
        XCTAssertEqual(restored.effectivePrincipal, name)
        user.domainController = "dc.other.example.com"
        XCTAssertFalse(user.matches(ticketPrincipal: name))
    }

    func testAmbiguousTimeoutDoesNotRetry() {
        XCTAssertFalse(Kerberos.failure(from: "timed out").unreachable)
        XCTAssertTrue(Kerberos.failure(from: "network is unreachable").unreachable)
    }

    func testOnlyMatchingRealm() {
        let ad = Credential(kind: .kerberos, user: "alex@example.com")
        XCTAssertFalse(ad.matches(ticketPrincipal: "alex@OTHER.EXAMPLE.COM"))
        XCTAssertTrue(ad.matches(ticketPrincipal: "Alex@EXAMPLE.COM"))
    }

    func testRenewalWindowAndRetry() {
        let now = Date.now
        var state = TicketManager.State()
        let ticket = KerberosTicket(principal: "alex@EXAMPLE.COM", expires: now.addingTimeInterval(3600))
        state.observe(ticket, now: now)
        state.observe(ticket, now: now.addingTimeInterval(1200))
        XCTAssertFalse(state.due(at: now.addingTimeInterval(1799)))
        XCTAssertTrue(state.due(at: now.addingTimeInterval(1800)))
        state.failure = Kerberos.failure(from: "Pre-authentication failed")
        XCTAssertFalse(state.due(at: .distantFuture))
        state.failure = Kerberos.failure(from: "unable to reach any KDC")
        state.retryAt = now.addingTimeInterval(1900)
        XCTAssertFalse(state.due(at: now.addingTimeInterval(1801)))
        XCTAssertTrue(state.due(at: now.addingTimeInterval(1901)))
        state.busy = true
        XCTAssertFalse(state.due(at: .distantFuture))
    }

    func testShortLivedTicket() {
        let now = Date.now
        let ticket = KerberosTicket(principal: "alex@EXAMPLE.COM", expires: now.addingTimeInterval(600))
        XCTAssertEqual(ticket.renewalDate(now: now), now.addingTimeInterval(300))
    }

    func testLocalTicketEnumeration() {
        XCTAssertTrue(Kerberos.tickets().allSatisfy { !$0.principal.isEmpty })
    }
}
