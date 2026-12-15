import XCTest
@testable import MagicMount

extension XCTestCase {
    /// Defaults of their own that disappear after the test, so runs leave no plist behind.
    func scratchDefaults() -> UserDefaults {
        let name = "magicmount.tests.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: name)
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Preferences/\(name).plist")
            try? FileManager.default.removeItem(at: file)
        }
        return UserDefaults(suiteName: name)!
    }
}

/// The store against a made-up system: no keychain, no network, no mounts.
final class FakeSystem: SystemServices, @unchecked Sendable {
    let issued = Locked<[KerberosTicket]>([])
    let requests = Locked(0)
    func tickets() -> [KerberosTicket] { issued.value }
    func signIn(_ user: Credential, password: String, cancelled: Locked<Bool>) -> Result<String, Kerberos.Failure> {
        requests.modify { $0 += 1 }
        let name = "a123@AD.EXAMPLE.COM"
        issued.value = [KerberosTicket(principal: name, expires: Date.now.addingTimeInterval(3600))]
        return .success(name)
    }
    let passwords = Locked<[UUID: String]>([:])
    let answer = Locked(Reachability.Answer.reachable)
    let authenticated = Locked(false)
    func authorize(on address: ServerAddress, credential: Credential, password: String) -> Bool { authenticated.value }
    let listing = Locked<Result<[String], ConnectError>>(.success([]))
    /// NetFS result per share name; missing ones mount fine.
    let mountCodes = Locked<[String: Int32]>([:])
    let mounted = Locked<[Volumes.Mount]>([])
    let mountCalls = Locked<[String]>([])

    func password(for id: UUID) -> String? { passwords.value[id] }
    func hasPassword(for id: UUID) -> Bool { passwords.value[id] != nil }
    func setPassword(_ password: String, for id: UUID, label: String) -> Bool {
        passwords.modify { $0[id] = password }
        return true
    }
    func deletePassword(for id: UUID) { passwords.modify { $0[id] = nil } }

    func check(host: String, port: Int, timeout: TimeInterval) -> Reachability.Answer { answer.value }

    func shares(on address: ServerAddress, credential: Credential?, password: String?,
                guest: Bool) -> Result<[String], ConnectError> { listing.value }

    func mount(_ url: URL, credential: Credential?, password: String?, guest: Bool,
               allowsUI: Bool) -> Mounter.Result {
        let name = url.lastPathComponent
        mountCalls.modify { $0.append(name) }
        let code = mountCodes.value[name] ?? 0
        guard code == 0 else { return Mounter.Result(code: code, mountPoint: nil) }
        let suffix = mounted.value.contains { $0.share == name } ? "-1" : ""
        let point = URL(fileURLWithPath: "/Volumes/\(name)\(suffix)")
        mounted.modify { $0.append(Volumes.Mount(host: url.host() ?? "", share: name, port: url.port, user: guest ? "guest" : credential?.trimmedUser, mountPoint: point)) }
        return Mounter.Result(code: 0, mountPoint: point)
    }

    func smbMounts() -> [Volumes.Mount] { mounted.value }

    func unmount(_ mountPoint: URL) -> Int32 {
        mounted.modify { $0.removeAll { $0.mountPoint == mountPoint } }
        return 0
    }
}

@MainActor
final class StoreTests: XCTestCase {
    private func makeStore(_ system: FakeSystem) -> ShareStore {
        ShareStore(defaults: scratchDefaults(), system: system)
    }

    private func waitUntilIdle(_ store: ShareStore, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            if store.busy.isEmpty { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the job didn't finish", file: file, line: line)
    }

    /// A server signed in with a user whose password is in the fake keychain.
    private func addServer(_ store: ShareStore, chosen: [String] = []) async -> Server {
        let credential = Credential(user: "anna")
        XCTAssertTrue(store.save(credential, password: "secret"))
        var server = Server()
        server.address = "nas"
        server.credentialID = credential.id
        server.chosen = chosen
        store.save(server)
        await waitUntilIdle(store)
        return store.servers.first { $0.id == server.id }!
    }

    func testListedDenialAfterAuthenticationDoesNotBlockAccount() async {
        let system = FakeSystem(), store = makeStore(system)
        system.listing.value = .success(["Denied", "Other"])
        system.mountCodes.value = ["Denied": EAUTH]
        let server = await addServer(store, chosen: ["Denied", "Other"])
        XCTAssertEqual(store.state(of: store.shares(of: server).first { $0.name == "Denied" }!), .noAccess)
        XCTAssertEqual(store.managed.count, 1)
        XCTAssertFalse(store.blocked(server.credentialID!))
    }

    func testListingFailureRequiresSeparateProofBeforeTreatingEAUTHAsDenial() async {
        for valid in [false, true] {
            let system = FakeSystem(), store = makeStore(system)
            system.listing.value = .failure(.other("broken pipe"))
            system.authenticated.value = valid
            system.mountCodes.value = ["Denied": EAUTH]
            let server = await addServer(store, chosen: ["Denied", "Other"])
            XCTAssertEqual(store.blocked(server.credentialID!), !valid)
            XCTAssertEqual(store.managed.count, valid ? 1 : 0)
        }
    }

    func testParallelProfiles() async throws {
        let system = FakeSystem(), store = makeStore(system)
        let a = await addServer(store, chosen: ["Media"])
        let bob = Credential(user: "bob")
        XCTAssertTrue(store.save(bob, password: "fixture"))
        let b = Server(address: "NAS:445", credentialID: bob.id, chosen: ["Media"])
        store.save(b)
        await waitUntilIdle(store)
        XCTAssertNil(store.server(named: "nas"))
        XCTAssertEqual(store.server(named: "nas#bob")?.id, b.id)
        XCTAssertEqual(store.managed.count, 2)
        let first = try XCTUnwrap(store.shares(of: a).first)
        let second = try XCTUnwrap(store.shares(of: b).first)
        XCTAssertEqual(store.managed[second.id]?.user, "bob")
        _ = await store.disconnectNow(first)
        store.refresh()
        XCTAssertTrue(store.state(of: second).isConnected)
        XCTAssertEqual(system.mounted.value.map(\.user), ["bob"])
    }

    func testADRenameRecoversOnlyOwnMatchingMounts() async throws {
        let system = FakeSystem(), store = makeStore(system)
        var user = Credential(kind: .kerberos, user: "a123@ad.example.com", renewsTicket: false)
        store.save(user, password: "fixture")
        for _ in 0..<500 where store.isSigningIn { try? await Task.sleep(for: .milliseconds(1)) }
        let server = Server(address: "nas", credentialID: user.id, chosen: ["Media", "Other"], connectsAllAutomatically: false)
        store.update(server)
        let shares = store.shares(of: server)
        let mounts = shares.map { Volumes.Mount(host: "nas", share: $0.name, port: nil, user: "AD.EXAMPLE.COM;a123", mountPoint: URL(fileURLWithPath: "/Volumes/" + $0.name)) }
        system.mounted.value = mounts
        store.managed[shares[0].id] = mounts[0]
        store.refresh()
        user.user = "alex@example.com"
        store.save(user, password: "")
        store.refresh()
        XCTAssertFalse(store.hasConnectedShare)
        user.bind("a123@AD.EXAMPLE.COM")
        store.confirm(user)
        store.refresh()
        XCTAssertTrue(store.state(of: shares[0]).isConnected)
        XCTAssertEqual(store.externalMounts, [mounts[1]])
        user.user = "bob@example.com"
        store.save(user, password: "")
        user.bind("bob@AD.EXAMPLE.COM")
        store.confirm(user)
        store.refresh()
        XCTAssertFalse(store.hasConnectedShare)
        XCTAssertEqual(store.externalMounts, mounts)
    }

    func testCLISignInAcceptsConfirmedAlias() async {
        let defaults = scratchDefaults()
        let system = FakeSystem()
        let store = ShareStore(defaults: defaults, system: system)
        let runner = CommandRunner(store: store, settings: AppSettings(defaults: defaults),
                                   showSettings: { _ in }, applyMenuBarIcon: {})
        let response = await runner.run(.init(arguments: ["user", "add", "alex@example.com", "--ad"], password: "fixture"))
        XCTAssertEqual(response.status, CLI.Exit.ok, response.output)
        XCTAssertTrue(response.output.contains("a123@AD.EXAMPLE.COM"))
        let status = await runner.run(.init(arguments: ["ticket", "status", "alex@example.com"]))
        XCTAssertEqual(status.status, CLI.Exit.ok)
        XCTAssertTrue(status.output.contains("a123@AD.EXAMPLE.COM"))
        XCTAssertEqual(system.requests.value, 1)
    }

    func testRenewingTicketDoesNotStartUnrequestedServerJobs() async {
        let system = FakeSystem()
        let store = makeStore(system)
        let user = Credential(kind: .kerberos, user: "alex@example.com", renewsTicket: false)
        store.save(user, password: "fixture")
        for _ in 0..<500 where store.isSigningIn { try? await Task.sleep(for: .milliseconds(1)) }
        guard let resolved = store.credentials.first else { return XCTFail() }
        XCTAssertEqual(resolved.effectivePrincipal, "a123@AD.EXAMPLE.COM")
        let server = Server(address: "nas", credentialID: user.id, chosen: ["Media"], connectsAllAutomatically: false)
        store.update(server)
        store.tickets.check(resolved, store: store, manual: true)
        for _ in 0..<500 where store.isSigningIn { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(system.requests.value, 2)
        XCTAssertFalse(store.isBusy(server))
        XCTAssertTrue(system.mountCalls.value.isEmpty)
    }

    func testEmptyServerDiscoversOnRestart() async {
        let defaults = scratchDefaults(), system = FakeSystem()
        let initial = ShareStore(defaults: defaults, system: system)
        initial.update(Server(address: "nas", usesGuest: true))
        system.listing.value = .success(["Media"])
        let restarted = ShareStore(defaults: defaults, system: system)
        await waitUntilIdle(restarted)
        XCTAssertEqual(system.mountCalls.value, ["Media"])
    }

    func testExternalMountNeedsExplicitAdoption() async throws {
        let system = FakeSystem()
        let mount = Volumes.Mount(host: "nas", share: "Media", port: 8445, user: "anna", mountPoint: URL(fileURLWithPath: "/Volumes/Media"))
        system.mounted.value = [mount]
        let store = makeStore(system)
        let anna = Credential(user: "anna"), other = Credential(user: "other")
        store.save(anna, password: "fixture")
        store.save(other, password: "fixture")
        await store.disconnectAllNow()
        XCTAssertEqual(store.externalMounts, [mount])
        XCTAssertFalse(store.adopt(mount, credential: other))
        XCTAssertTrue(store.adopt(mount, credential: anna))
        XCTAssertTrue(store.externalMounts.isEmpty)
        XCTAssertEqual(store.servers.first?.parsedAddress?.port, 8445)
        XCTAssertTrue(store.hasConnectedShare)
        system.mounted.value = [Volumes.Mount(host: "nas", share: "Media", port: 8445, user: "other", mountPoint: mount.mountPoint)]
        await store.disconnectAllNow()
        XCTAssertEqual(system.mounted.value.count, 1)
        XCTAssertFalse(store.hasConnectedShare)
    }

    func testRejectionStopsOtherServersAndSurvivesRestart() async {
        let defaults = scratchDefaults(), system = FakeSystem()
        let store = ShareStore(defaults: defaults, system: system)
        system.listing.value = .failure(.signIn)
        let server = await addServer(store, chosen: ["Media"])
        let second = Server(address: "nas2", credentialID: server.credentialID, chosen: ["Backup"])
        store.update(second)
        system.listing.value = .success(["Media"])
        let restarted = ShareStore(defaults: defaults, system: system)
        await waitUntilIdle(restarted)
        XCTAssertTrue(restarted.rejectedPassword.contains(second.id))
        XCTAssertTrue(system.mountCalls.value.isEmpty)
    }

    func testNetworkLossLeavesVolumeMountedAndRecoveryClearsWait() async {
        let system = FakeSystem(), store = makeStore(system)
        system.listing.value = .success(["Media"])
        let server = await addServer(store, chosen: ["Media"])
        XCTAssertTrue(store.hasConnectedShare)
        for _ in 0..<LossTracker.missesUntilLost { store.finishHealth([(server.id, true, false)]) }
        XCTAssertTrue(store.unreachable.contains(server.id))
        XCTAssertEqual(system.mounted.value.count, 1)
        store.finishHealth([(server.id, true, true)])
        XCTAssertFalse(store.unreachable.contains(server.id))
        XCTAssertNil(store.nextAttempt[server.id])
        XCTAssertEqual(system.mountCalls.value, ["Media"])
    }

    func testDisconnectAllCancelsBeforeDiscovery() async {
        let system = FakeSystem(), store = makeStore(system)
        system.listing.value = .success(["Media"])
        store.save(Server(address: "nas", usesGuest: true))
        await store.disconnectAllNow()
        await waitUntilIdle(store)
        XCTAssertTrue(system.mountCalls.value.isEmpty)
    }

    func testRejectedTicketSurvivesRestartUntilPasswordChange() {
        let defaults = scratchDefaults()
        let id = UUID()
        let first = TicketManager(defaults: defaults)
        first.record(Kerberos.failure(from: "Pre-authentication failed"), for: id)
        let second = TicketManager(defaults: defaults)
        XCTAssertTrue(second.isBlocked(id))
        XCTAssertFalse(second.isBlocked(UUID()))
        second.forget(id)
        XCTAssertTrue(second.isBlocked(id))
        second.forget(id, reset: true)
        XCTAssertFalse(first.isBlocked(id))
    }

    func testADImportKeepsTicketSettingsWithoutTrustingAController() throws {
        let store = makeStore(FakeSystem())
        let data = Data(#"{"address":"nas.example.com","signIn":"user","user":"alex@ad.example.com","activeDirectory":true,"renewsTicket":false,"domainController":"dc.example.com"}"#.utf8)
        let entry = try JSONDecoder().decode(ConfigFile.Entry.self, from: data)
        let result = store.importServers([entry])
        XCTAssertEqual(result.needPassword, ["alex@ad.example.com"])
        let user = try XCTUnwrap(store.credentials.first)
        XCTAssertTrue(user.isActiveDirectory)
        XCTAssertFalse(user.renewsTicket)
        XCTAssertTrue(user.domainController.isEmpty)
        XCTAssertEqual(store.exportServers().first?.activeDirectory, true)
        XCTAssertNil(store.exportServers(withUsers: false).first?.activeDirectory)
        XCTAssertNil(store.exportServers(withUsers: false).first?.renewsTicket)
    }

    func testFoundSharesConnect() async {
        let system = FakeSystem()
        system.listing.value = .success(["Media", "Backup"])
        let store = makeStore(system)
        let server = await addServer(store)
        XCTAssertEqual(Set(system.mountCalls.value), ["Media", "Backup"])
        for share in store.shares(of: server) {
            XCTAssertTrue(store.state(of: share).isConnected, share.name)
        }
        XCTAssertNil(store.serverErrors[server.id])
        XCTAssertEqual(store.health, .fine)
    }

    func testRejectedPasswordStopsTrying() async {
        let system = FakeSystem()
        system.listing.value = .failure(.signIn)
        let store = makeStore(system)
        let server = await addServer(store, chosen: ["Media"])
        XCTAssertEqual(store.serverErrors[server.id], .signIn)
        XCTAssertTrue(store.rejectedPassword.contains(server.id))
        XCTAssertTrue(system.mountCalls.value.isEmpty, "nothing mounts with a rejected password")
        XCTAssertEqual(store.health, .problem)
    }

    func testUnreachableServerWaits() async {
        let system = FakeSystem()
        system.answer.value = .unknownHost
        let store = makeStore(system)
        let server = await addServer(store, chosen: ["Media"])
        XCTAssertTrue(store.unreachable.contains(server.id))
        XCTAssertEqual(store.serverErrors[server.id], .unknownHost)
        XCTAssertTrue(system.mountCalls.value.isEmpty)
    }

    func testListedShareWithoutAccessIsNoAccess() async {
        let system = FakeSystem()
        system.listing.value = .success(["Media", "Admin"])
        system.mountCodes.value = ["Admin": ENOENT]
        let store = makeStore(system)
        let server = await addServer(store)
        let admin = store.shares(of: server).first { $0.name == "Admin" }!
        let media = store.shares(of: server).first { $0.name == "Media" }!
        XCTAssertEqual(store.state(of: admin), .noAccess)
        XCTAssertTrue(store.state(of: media).isConnected)
        let retry = store.sharesToMount(server.id, found: .success(["Media", "Admin"]), interactive: true, only: nil)
        XCTAssertEqual(retry?.map(\.name), ["Admin"])
        XCTAssertEqual(store.state(of: admin), .noAccess, "Keep the label until access is confirmed")
        XCTAssertTrue(ShareMatrix.names(of: server).contains("Admin"))
    }

    func testRemovingUserDeletesPassword() async {
        let system = FakeSystem()
        let store = makeStore(system)
        let server = await addServer(store, chosen: ["Media"])
        let credential = store.credential(for: server)!
        XCTAssertTrue(store.hasPassword(credential))
        store.remove(credential)
        XCTAssertFalse(system.hasPassword(for: credential.id))
        XCTAssertTrue(store.servers.first!.needsUser)
    }
}
