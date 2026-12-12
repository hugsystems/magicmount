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
    let passwords = Locked<[UUID: String]>([:])
    let answer = Locked(Reachability.Answer.reachable)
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
        let point = URL(fileURLWithPath: "/Volumes/\(name)")
        mounted.modify { $0.append(Volumes.Mount(host: url.host() ?? "", path: name.lowercased(), mountPoint: point)) }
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
