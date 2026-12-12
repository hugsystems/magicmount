import AppKit
import Network

enum ShareState: Equatable {
    case disconnected
    case connecting
    case connected(URL)
    case failed(ConnectError)
    /// The server lists the share, but this account may not open it.
    case noAccess

    var isConnected: Bool {
        if case .connected = self { true } else { false }
    }
}

/// One share on a server, as the menu shows it.
struct ServerShare: Identifiable, Hashable {
    let serverID: Server.ID
    let name: String
    let url: URL?

    var id: String { Self.key(serverID, name) }

    static func key(_ serverID: Server.ID, _ name: String) -> String {
        serverID.uuidString + "/" + name.lowercased()
    }
}

/// Keeps servers and users, finds shares, mounts them and reconnects in the background.
///
/// Each server gets one job at a time: check that it answers,
/// list the shares, then mount them one after the other. A server that doesn't answer
/// waits longer each time (see `Backoff`); a new network or waking up starts over.
@MainActor
@Observable
final class ShareStore {
    private(set) var servers: [Server] = []
    private(set) var credentials: [Credential] = []
    private(set) var states: [ServerShare.ID: ShareState] = [:]
    /// Why a server couldn't be used, shown in the menu.
    private(set) var serverErrors: [Server.ID: ConnectError] = [:]
    /// Servers that don't answer, usually because the Mac is on another network.
    private(set) var unreachable: Set<Server.ID> = []
    /// Servers with a job running.
    private(set) var busy: Set<Server.ID> = []

    /// Sheets shown in Settings.
    var editingServer: Server?
    var editingCredential: Credential?

    /// Shares that must not reconnect on their own: the user disconnected them,
    /// or the account may not open them.
    private var paused: Set<ServerShare.ID> = []
    /// Servers whose password was rejected. Trying it again could lock the account.
    private var pausedServers: Set<Server.ID> = []
    /// Servers whose password was rejected; the menu offers to change it.
    private(set) var rejectedPassword: Set<Server.ID> = []
    @ObservationIgnored private var failures: [Server.ID: Int] = [:]
    @ObservationIgnored private var nextAttempt: [Server.ID: Date] = [:]
    @ObservationIgnored private var lastDiscovery: [Server.ID: Date] = [:]
    /// Share names each server listed last time, lowercased.
    @ObservationIgnored private var listed: [Server.ID: Set<String>] = [:]
    /// What the user asked for while the server's job was running: the whole server
    /// (`nil`) or one share. Runs right after the job.
    @ObservationIgnored private var queued: [Server.ID: ServerShare?] = [:]
    /// Counts saved passwords, so a job that started with an older one doesn't pause the server.
    @ObservationIgnored private var passwordGeneration = 0
    @ObservationIgnored private var pendingNetworkChange: Task<Void, Never>?
    /// The network last seen, to ignore the same network reported again.
    @ObservationIgnored private var network: String?
    @ObservationIgnored private var losses = LossTracker()
    @ObservationIgnored private var isChecking = false
    @ObservationIgnored private var healthTimer: Timer?

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let defaults: UserDefaults
    /// Keychain, network and mounting; a fake in tests.
    nonisolated let system: SystemServices

    /// How often Magic Mount looks for new shares on a server.
    private static let discoveryInterval: TimeInterval = 15 * 60

    init(defaults: UserDefaults = .standard, system: SystemServices = LiveSystem()) {
        self.defaults = defaults
        self.system = system
        load()
        loadNoAccess()
        Log.info("Magic Mount \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") started with \(servers.count) servers")
        refresh()
        observeSystem()
        connectAutomatically()
    }

    // MARK: Reading

    func shares(of server: Server) -> [ServerShare] {
        server.chosen.map { ServerShare(serverID: server.id, name: $0, url: server.parsedAddress?.url(share: $0)) }
    }

    var allShares: [ServerShare] {
        servers.flatMap(shares(of:))
    }

    func state(of share: ServerShare) -> ShareState {
        states[share.id] ?? .disconnected
    }

    func credential(for server: Server) -> Credential? {
        credentials.first { $0.id == server.credentialID }
    }

    func servers(using credential: Credential) -> [Server] {
        servers.filter { $0.credentialID == credential.id }
    }

    var hasFailure: Bool {
        !serverErrors.isEmpty || states.values.contains { if case .failed = $0 { true } else { false } }
    }

    enum Health: Equatable {
        case fine
        /// An automatic share waits for its server, which doesn't answer on this network.
        case waiting
        /// Something needs the user: a rejected password, a failed share.
        case problem
    }

    /// Drives the dot on the menu bar icon.
    var health: Health {
        if hasFailure { return .problem }
        let waits = servers.contains { server in shares(of: server).contains(where: isWaiting) }
        return waits ? .waiting : .fine
    }

    /// An automatic share whose server doesn't answer on this network. Orange in the menu.
    func isWaiting(_ share: ServerShare) -> Bool {
        guard let server = server(for: share), unreachable.contains(server.id) else { return false }
        return server.connectsAutomatically(share.name) && !paused.contains(share.id) && !state(of: share).isConnected
    }

    func server(for share: ServerShare) -> Server? {
        servers.first { $0.id == share.serverID }
    }

    /// Finds a server by its address or title, ignoring case. `nas:8445` is not `nas`.
    func server(named name: String) -> Server? {
        let name = name.trimmingCharacters(in: .whitespaces)
        if let key = ServerAddress(name)?.key, let found = servers.first(where: { $0.parsedAddress?.key == key }) {
            return found
        }
        return servers.first { $0.title.caseInsensitiveCompare(name) == .orderedSame }
            ?? servers.first { $0.address.caseInsensitiveCompare(name) == .orderedSame }
    }

    func credential(named name: String) -> Credential? {
        credentials.first { $0.trimmedUser.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Saves a change to which shares are used or automatic, from the server list.
    func updateShares(_ server: Server) {
        upsert(server)
        persist()
        connectAutomatically()
    }

    /// Turns automatic connection on or off for one share.
    func setAutomatic(_ isOn: Bool, share: ServerShare) {
        guard var server = server(for: share) else { return }
        server.setAutomatic(isOn, share: share.name)
        upsert(server)
        persist()
        Log.info("\(share.name) connects automatically: \(isOn)")
        if isOn { connectAutomatically() }
    }

    var hasConnectedShare: Bool {
        states.values.contains(where: \.isConnected)
    }

    /// Matches the shares against the volumes macOS has mounted.
    func refresh() {
        let mounts = system.smbMounts()
        for share in allShares {
            guard let url = share.url else { continue }
            if let mountPoint = Volumes.mountPoint(for: url, in: mounts) {
                states[share.id] = .connected(mountPoint)
            } else if state(of: share).isConnected {
                states[share.id] = .disconnected
                Log.info("\(share.name) is no longer connected")
            }
        }
    }

    // MARK: Editing servers

    func save(_ server: Server) {
        var server = server
        server.normalize()
        // Saved from the editor or the command line: the sign-in is a choice now.
        server.needsUser = false
        upsert(server)
        persist()
        Log.info("Saved server \(server.title) with \(server.chosen.count) shares")
        for share in shares(of: server) where state(of: share) != .noAccess { states[share.id] = nil }
        start(server, interactive: true)
    }

    /// Saves a server without starting a job, for edits that don't change how it connects.
    func update(_ server: Server) {
        upsert(server)
        persist()
    }

    func remove(_ server: Server) {
        servers.removeAll { $0.id == server.id }
        states = states.filter { !$0.key.hasPrefix(server.id.uuidString) }
        saveNoAccess()
        serverErrors[server.id] = nil
        unreachable.remove(server.id)
        pausedServers.remove(server.id)
        rejectedPassword.remove(server.id)
        paused = paused.filter { !$0.hasPrefix(server.id.uuidString) }
        failures[server.id] = nil
        nextAttempt[server.id] = nil
        lastDiscovery[server.id] = nil
        listed[server.id] = nil
        queued[server.id] = nil
        losses.forget(server.id)
        persist()
        Log.info("Removed server \(server.title)")
    }

    /// Lists the shares for the editor without saving anything.
    /// `password` is one typed in the editor and not saved yet.
    nonisolated func findShares(on server: Server, credential: Credential?, password: String?) async -> Result<[String], ConnectError> {
        var server = server
        server.normalize()
        guard let parsed = server.parsedAddress else { return .success([]) }
        let guest = server.signsInAsGuest
        let system = system
        return await Blocking.run {
            let password = password ?? credential.flatMap { system.password(for: $0.id) }
            if credential != nil, (password ?? "").isEmpty { return .failure(.signIn) }
            switch system.check(host: parsed.host, port: parsed.port ?? 445, timeout: 4) {
            case .reachable: break
            case .unknownHost: return .failure(.unknownHost)
            case .unreachable: return .failure(.unreachable)
            }
            return system.shares(on: parsed, credential: credential, password: password, guest: guest)
        }
    }

    /// Whether the keychain holds a password for this user.
    func hasPassword(_ credential: Credential) -> Bool {
        system.hasPassword(for: credential.id)
    }

    private func upsert(_ server: Server) {
        var server = server
        if server.credentialID != nil || server.usesGuest { server.needsUser = false }
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
        } else {
            servers.append(server)
        }
    }

    // MARK: Editing users

    /// False when the keychain didn't take the password; nothing is saved then.
    @discardableResult
    func save(_ credential: Credential, password: String) -> Bool {
        if !password.isEmpty,
           !system.setPassword(password, for: credential.id, label: Keychain.label(user: credential.user)) {
            Log.error("The keychain didn't save the password for \(credential.user)")
            return false
        }
        if !password.isEmpty {
            passwordGeneration += 1
            // A new password: servers that rejected the old one may try again.
            for server in servers(using: credential) {
                rejectedPassword.remove(server.id)
                pausedServers.remove(server.id)
            }
        }
        if let index = credentials.firstIndex(where: { $0.id == credential.id }) {
            credentials[index] = credential
        } else {
            credentials.append(credential)
        }
        persist()
        Log.info("Saved user \(credential.user)")
        for server in servers(using: credential) {
            start(server, interactive: true)
        }
        return true
    }

    /// After an import: one user, new or already here, for these servers. Replaces `previous`,
    /// a name from the file, when it is left without servers.
    @discardableResult
    func signIn(_ name: String, password: String, servers titles: [String], replacing previous: String? = nil) -> Bool {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return false }
        let existing = credential(named: name)
        // An empty password is fine for a user whose password is already in the keychain.
        guard !password.isEmpty || existing.map(hasPassword) == true else { return false }
        let credential = existing ?? Credential(user: name)
        // The password first: when the keychain fails, nothing changes.
        if !password.isEmpty,
           !system.setPassword(password, for: credential.id, label: Keychain.label(user: credential.user)) {
            Log.error("The keychain didn't save the password for \(credential.user)")
            return false
        }
        if !password.isEmpty { passwordGeneration += 1 }
        if !credentials.contains(where: { $0.id == credential.id }) { credentials.append(credential) }
        for index in servers.indices where titles.contains(servers[index].title) {
            servers[index].credentialID = credential.id
            servers[index].usesGuest = false
            servers[index].needsUser = false
        }
        if let previous, let old = self.credential(named: previous), old.id != credential.id,
           servers(using: old).isEmpty, !hasPassword(old) {
            credentials.removeAll { $0.id == old.id }
        }
        return save(credential, password: "")
    }

    /// The user most servers sign in with, for the question after an import.
    var mostUsedCredential: Credential? {
        let counts = credentials.map { ($0, servers(using: $0).count) }
        guard let top = counts.map(\.1).max(), top > 0 else { return nil }
        return counts.first { $0.1 == top }?.0
    }

    func remove(_ credential: Credential) {
        credentials.removeAll { $0.id == credential.id }
        for index in servers.indices where servers[index].credentialID == credential.id {
            // Not silently on to the macOS sign-in: the user picks a new one.
            servers[index].credentialID = nil
            servers[index].needsUser = true
        }
        system.deletePassword(for: credential.id)
        persist()
        Log.info("Removed user \(credential.user)")
    }

    // MARK: Connecting

    func connect(_ share: ServerShare) {
        paused.remove(share.id)
        guard let server = servers.first(where: { $0.id == share.serverID }) else { return }
        start(server, interactive: true, only: share)
    }

    func connectAll() {
        paused.removeAll()
        for server in servers {
            start(server, interactive: true)
        }
    }

    func disconnect(_ share: ServerShare) {
        Task { await disconnectNow(share) }
    }

    /// Returns false when macOS refused, for example because a file is still open.
    @discardableResult
    func disconnectNow(_ share: ServerShare) async -> Bool {
        guard case .connected(let mountPoint) = state(of: share) else { return true }
        paused.insert(share.id)
        do {
            try await FileManager.default.unmountVolume(at: mountPoint, options: [])
            states[share.id] = .disconnected
            Log.info("Disconnected \(share.name)")
            return true
        } catch {
            states[share.id] = .failed(.other(error.localizedDescription))
            Log.error("Disconnecting \(share.name) failed: \(error.localizedDescription)")
            return false
        }
    }

    func disconnectAll() {
        allShares.forEach(disconnect)
    }

    /// Disconnects every share and waits until done.
    func disconnectAllNow() async {
        for share in allShares where state(of: share).isConnected {
            await disconnectNow(share)
        }
    }

    /// Connects a whole server, as "Connect All" does for one server.
    func connect(_ server: Server) {
        for share in shares(of: server) { paused.remove(share.id) }
        start(server, interactive: true)
    }

    func isBusy(_ server: Server) -> Bool {
        busy.contains(server.id)
    }

    /// Runs from the timer, on wake and on network changes. Skips servers that wait.
    private func connectAutomatically() {
        let now = Date.now
        for server in servers where server.connectsAnyAutomatically && !server.needsUser && !pausedServers.contains(server.id) {
            if let next = nextAttempt[server.id], next > now { continue }
            let due = lastDiscovery[server.id].map { now.timeIntervalSince($0) > Self.discoveryInterval } ?? true
            let missing = shares(of: server).contains {
                server.connectsAutomatically($0.name) && !paused.contains($0.id)
                    && !state(of: $0).isConnected && state(of: $0) != .noAccess
            }
            if (server.usesAllShares && server.newSharesConnectAutomatically && due) || missing {
                start(server, interactive: false)
            }
        }
    }

    /// One job for one server. `interactive`: the user asked for it, so waiting times
    /// are ignored and macOS may show its login window.
    private func start(_ server: Server, interactive: Bool, only: ServerShare? = nil) {
        guard let address = server.parsedAddress else { return }
        if busy.contains(server.id) {
            // A click or a new password isn't lost: it runs right after the current job.
            if interactive {
                if let earlier = queued[server.id] {
                    queued[server.id] = .some(earlier == only ? only : nil)
                } else {
                    queued[server.id] = .some(only)
                }
            }
            return
        }
        // Waits for a user from the import question; only a click connects it.
        guard interactive || !server.needsUser else { return }
        if interactive {
            pausedServers.remove(server.id)
            rejectedPassword.remove(server.id)
            failures[server.id] = nil
            nextAttempt[server.id] = nil
        }
        let credential = credential(for: server)
        let generation = passwordGeneration
        let guest = server.signsInAsGuest
        let discovers = only == nil && (interactive || server.usesAllShares
            && (lastDiscovery[server.id].map { -$0.timeIntervalSinceNow > Self.discoveryInterval } ?? true))
        busy.insert(server.id)
        Log.info("\(interactive ? "Connecting" : "Reconnecting") \(server.title)\(only.map { " (\($0.name))" } ?? "")")

        let system = system
        Task { [weak self] in
            let password = await Blocking.run { credential.flatMap { system.password(for: $0.id) } }
            // No password from the keychain: an empty one would only cost a failed sign-in.
            if credential != nil, (password ?? "").isEmpty {
                self?.finishSignInFailure(server.id, generation: generation)
                return
            }
            let answer = await Blocking.run { system.check(host: address.host, port: address.port ?? 445, timeout: 4) }
            guard case .reachable = answer else {
                self?.finishUnreachable(server.id, interactive: interactive,
                                        unknownHost: { if case .unknownHost = answer { true } else { false } }())
                return
            }
            var found: Result<[String], ConnectError>?
            if discovers {
                found = await Blocking.run {
                    system.shares(on: address, credential: credential, password: password, guest: guest)
                }
                if case .failure(.signIn) = found, credential != nil {
                    self?.finishSignInFailure(server.id, generation: generation)
                    return
                }
            }
            guard let toMount = self?.sharesToMount(server.id, found: found, interactive: interactive, only: only) else { return }
            for share in toMount {
                guard let url = share.url else { continue }
                Log.info("Mounting \(url.absoluteString)")
                let result = await Blocking.run {
                    system.mount(url, credential: credential, password: password, guest: guest,
                                  allowsUI: interactive && credential == nil && !guest)
                }
                let stop = self?.finishMount(share, result: result, usedPassword: credential != nil && password != nil,
                                             generation: generation) ?? true
                if stop { break }
            }
            self?.finishJob(server.id)
        }
    }

    /// Ends a server's job and starts what the user asked for meanwhile.
    private func release(_ id: Server.ID) {
        busy.remove(id)
        guard let next = queued.removeValue(forKey: id),
              let server = servers.first(where: { $0.id == id }) else { return }
        start(server, interactive: true, only: next)
    }

    private func finishUnreachable(_ id: Server.ID, interactive: Bool, unknownHost: Bool) {
        defer { release(id) }
        let count = (failures[id] ?? 0) + 1
        failures[id] = count
        let delay = Backoff.delay(failures: count)
        nextAttempt[id] = Date.now.addingTimeInterval(delay)
        unreachable.insert(id)
        for share in allShares where share.serverID == id && state(of: share) == .connecting {
            states[share.id] = .disconnected
        }
        let title = servers.first { $0.id == id }?.title ?? ""
        Log.info("\(title) \(unknownHost ? "isn't known on this network" : "doesn't answer"), next try in \(Int(delay)) s")
        if interactive {
            serverErrors[id] = unknownHost ? .unknownHost : .unreachable
        }
    }

    /// The server rejected the saved password: stop retrying so the account doesn't get locked.
    private func finishSignInFailure(_ id: Server.ID, generation: Int) {
        defer { release(id) }
        unreachable.remove(id)
        // A new password came in while this job tried the old one; the queued job uses it.
        guard generation == passwordGeneration else { return }
        serverErrors[id] = .signIn
        pausedServers.insert(id)
        rejectedPassword.insert(id)
        Log.error("Stopped reconnecting \(servers.first { $0.id == id }?.title ?? ""): the password was rejected")
    }

    /// Takes in what the server listed and returns the shares still to mount.
    private func sharesToMount(_ id: Server.ID, found: Result<[String], ConnectError>?,
                               interactive: Bool, only: ServerShare?) -> [ServerShare]? {
        guard var server = servers.first(where: { $0.id == id }) else {
            busy.remove(id)
            queued[id] = nil
            return nil
        }
        unreachable.remove(id)
        switch found {
        case .success(let names):
            lastDiscovery[id] = .now
            listed[id] = Set(names.map { $0.lowercased() })
            serverErrors[id] = nil
            server.merge(found: names)
            upsert(server)
            persist()
            // Rights can change on the server, so shares without access get another try.
            for share in shares(of: server) where state(of: share) == .noAccess {
                paused.remove(share.id)
                states[share.id] = nil
            }
            saveNoAccess()
        case .failure(let error):
            lastDiscovery[id] = .now
            serverErrors[id] = error
        case nil:
            serverErrors[id] = nil
        }
        let mounts = system.smbMounts()
        let candidates = only.map { [$0] } ?? shares(of: server)
        return candidates.filter { share in
            guard let url = share.url else { return false }
            if let mountPoint = Volumes.mountPoint(for: url, in: mounts) {
                states[share.id] = .connected(mountPoint)
                return false
            }
            guard interactive || (!paused.contains(share.id) && server.connectsAutomatically(share.name)),
                  state(of: share) != .noAccess || interactive else { return false }
            states[share.id] = .connecting
            return true
        }
    }

    /// Returns true when the job should stop, for example after a rejected password.
    private func finishMount(_ share: ServerShare, result: Mounter.Result, usedPassword: Bool, generation: Int) -> Bool {
        // The server or share was removed meanwhile: stop the job.
        guard allShares.contains(share) else { return true }
        defer { saveNoAccess() }
        if result.succeeded, let url = share.url, let mountPoint = result.mountPoint ?? Volumes.mountPoint(for: url, in: system.smbMounts()) {
            states[share.id] = .connected(mountPoint)
            Log.info("Connected \(share.name) at \(mountPoint.path)")
            return false
        }
        let error = Mounter.error(for: result.code, listed: wasListed(share))
        Log.error("Connecting \(share.name) failed with code \(result.code): \(error.code)")
        switch error {
        case .cancelled:
            states[share.id] = .disconnected
            paused.insert(share.id)
        case .noAccess:
            states[share.id] = .noAccess
            paused.insert(share.id)
        case .mountedElsewhere:
            // Retrying won't help while the other mount exists.
            states[share.id] = .failed(error)
            paused.insert(share.id)
        case .signIn where usedPassword:
            states[share.id] = .failed(error)
            guard generation == passwordGeneration else { return true }
            serverErrors[share.serverID] = .signIn
            pausedServers.insert(share.serverID)
            rejectedPassword.insert(share.serverID)
            Log.error("Stopped reconnecting: the password was rejected")
            return true
        case .unreachable:
            states[share.id] = .failed(error)
            return true
        default:
            states[share.id] = .failed(error)
        }
        return false
    }

    /// Whether the server listed the share: this time, or else at some point before.
    private func wasListed(_ share: ServerShare) -> Bool {
        if let names = listed[share.serverID] { return names.contains(share.name.lowercased()) }
        guard let server = servers.first(where: { $0.id == share.serverID }) else { return false }
        return Server.list(server.known, contains: share.name)
    }

    private func finishJob(_ id: Server.ID) {
        defer { release(id) }
        for share in allShares where share.serverID == id && state(of: share) == .connecting {
            states[share.id] = .disconnected
        }
        let failed = allShares.contains { share in
            guard share.serverID == id, case .failed = state(of: share) else { return false }
            return true
        }
        if failed {
            let count = (failures[id] ?? 0) + 1
            failures[id] = count
            nextAttempt[id] = Date.now.addingTimeInterval(Backoff.delay(failures: count))
        } else {
            failures[id] = nil
            nextAttempt[id] = nil
        }
    }

    // MARK: Configuration files

    func exportServers(withUsers: Bool = true) -> [ConfigFile.Entry] {
        servers.map { server in
            var entry = ConfigFile.Entry(address: server.address)
            if let credential = credential(for: server) {
                entry.signIn = .user
                entry.user = withUsers ? credential.user : nil
            } else {
                entry.signIn = server.signsInAsGuest ? .guest : .macOS
            }
            // A config to hand out: every Mac picks its own user.
            if !withUsers, entry.signIn == .macOS { entry.signIn = .user }
            entry.shares = server.chosen
            entry.connectAutomatically = server.connectsAllAutomatically
            entry.automaticShares = server.chosen.filter(server.connectsAutomatically)
            entry.addsNewShares = server.usesAllShares
            return entry
        }
    }

    /// Adds the servers from a file. A server that is already there gets the file's settings,
    /// but only for the shares in the file, unless the file has all of them.
    /// Users are matched by name. A user whose password is in the keychain never goes to a
    /// server without asking: a strange file could send it anywhere.
    @discardableResult
    func importServers(_ entries: [ConfigFile.Entry]) -> ImportResult {
        var result = ImportResult()
        for entry in entries {
            guard let parsed = ServerAddress(entry.address) else {
                result.skipped.append(entry.address)
                continue
            }
            let existing = servers.first { $0.parsedAddress?.key == parsed.key }
            var server = existing ?? Server()
            let previousUser = existing.flatMap { credential(for: $0) }
            // A server already here keeps its address as typed; `NAS:445` is still `nas`.
            if existing == nil { server.address = entry.address }
            server.normalize()

            func ask(suggesting name: String? = nil) {
                // Keep the user this Mac already has for the server meanwhile.
                server.credentialID = previousUser?.id
                server.needsUser = previousUser == nil
                result.needUser.append(server.title)
                if let name { result.suggestedUsers[server.title] = name }
            }
            let name = entry.user?.trimmingCharacters(in: .whitespaces) ?? ""
            server.usesGuest = entry.signIn == .guest
            switch entry.signIn {
            case .guest, .macOS:
                server.credentialID = nil
                server.needsUser = false
            case .user where name.isEmpty:
                if previousUser == nil { ask() }
            case .user:
                let named = credential(named: name)
                if let named, named.id == previousUser?.id {
                    server.credentialID = named.id
                } else if let named, hasPassword(named) {
                    ask(suggesting: named.user)
                } else {
                    let credential = named ?? Credential(user: name)
                    if named == nil {
                        credentials.append(credential)
                        Log.info("Imported user \(name)")
                    }
                    server.credentialID = credential.id
                    server.needsUser = false
                }
                if let id = server.credentialID, let credential = credentials.first(where: { $0.id == id }),
                   !hasPassword(credential), !result.needPassword.contains(credential.user) {
                    result.needPassword.append(credential.user)
                }
            }

            let coversAll = existing == nil || (server.known + server.chosen).allSatisfy { Server.list(entry.shares, contains: $0) }
            for share in entry.shares where !Server.list(server.known, contains: share) {
                server.known.append(share)
            }
            if coversAll {
                for share in entry.shares where !Server.list(server.chosen, contains: share) {
                    server.chosen.append(share)
                }
                server.connectsAllAutomatically = entry.connectAutomatically
                server.autoShares = entry.connectAutomatically ? server.chosen : entry.automaticShares
                server.usesAllShares = entry.addsNewShares
            } else {
                // Only the shares in the file change; the others keep their checkboxes.
                for share in entry.shares {
                    if !server.isChosen(share) { server.chosen.append(share) }
                    let automatic = entry.connectAutomatically || Server.list(entry.automaticShares, contains: share)
                    if automatic != server.connectsAutomatically(share) { server.setAutomatic(automatic, share: share) }
                }
            }
            upsert(server)
            if existing == nil { result.added.append(server.title) } else { result.updated.append(server.title) }
        }
        persist()
        Log.info("Imported configuration: \(result.added.count) added, \(result.updated.count) updated")
        for server in servers where !result.needPassword.contains(credential(for: server)?.user ?? "\u{0}")
            && !result.needUser.contains(server.title) {
            if result.added.contains(server.title) || result.updated.contains(server.title) {
                start(server, interactive: false)
            }
        }
        return result
    }

    /// Version, servers and shares with their state, and the end of the log.
    /// No passwords: they are never in the store or the log.
    func diagnostics(logLines: Int = 80) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var lines = [
            "Magic Mount \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))",
            "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "Date: \(Date.now.formatted(.iso8601))",
            "",
        ]
        for server in servers {
            let signIn = credential(for: server).map { "user \($0.user)" } ?? (server.signsInAsGuest ? "guest" : "macOS")
            var flags: [String] = []
            if server.usesAllShares { flags.append("all shares") }
            if server.connectsAllAutomatically { flags.append("all automatic") }
            if unreachable.contains(server.id) { flags.append("unreachable") }
            lines.append("Server \(server.title) (\(signIn); \(flags.joined(separator: ", ")))")
            if let error = serverErrors[server.id] { lines.append("  Error: \(error.message)") }
            for share in shares(of: server) {
                let auto = server.connectsAutomatically(share.name) ? "auto" : "manual"
                lines.append("  \(share.name) [\(auto)]: \(Self.describe(state(of: share)))")
            }
        }
        if servers.isEmpty { lines.append("No servers") }
        lines.append("")
        lines.append("Log (last \(logLines) lines):")
        lines.append(contentsOf: Log.lastLines(logLines))
        return lines.joined(separator: "\n")
    }

    nonisolated static func describe(_ state: ShareState) -> String {
        switch state {
        case .disconnected: "disconnected"
        case .connecting: "connecting"
        case .connected(let url): "connected at \(url.path)"
        case .failed(let error): "failed: \(error.message)"
        case .noAccess: "no access"
        }
    }

    // MARK: Saving

    private enum Key {
        static let servers = "servers"
        static let credentials = "credentials"
        static let noAccess = "noAccess"
    }

    /// Shares without access are remembered across launches, so they stay hidden
    /// while their server is out of reach and can't be asked again.
    private func saveNoAccess() {
        defaults.set(states.filter { $0.value == .noAccess }.map(\.key).sorted(), forKey: Key.noAccess)
    }

    private func loadNoAccess() {
        let saved = Set(defaults.stringArray(forKey: Key.noAccess) ?? [])
        for share in allShares where saved.contains(share.id) {
            states[share.id] = .noAccess
            paused.insert(share.id)
        }
    }

    private func load() {
        let decoder = JSONDecoder()
        if let data = defaults.data(forKey: Key.servers),
           let saved = try? decoder.decode([Server].self, from: data) {
            servers = saved
            if let data = defaults.data(forKey: Key.credentials),
               let saved = try? decoder.decode([Credential].self, from: data) {
                credentials = saved
            }
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(servers) { defaults.set(data, forKey: Key.servers) }
        if let data = try? encoder.encode(credentials) { defaults.set(data, forKey: Key.credentials) }
    }

    // MARK: Background reconnect

    /// A new network or waking up: servers may answer again, so waiting starts over.
    private func startOver(_ reason: String, after delay: Duration) {
        pendingNetworkChange?.cancel()
        pendingNetworkChange = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            Log.info(reason)
            self.failures.removeAll()
            self.nextAttempt.removeAll()
            self.refresh()
            self.connectAutomatically()
        }
    }

    private func observeSystem() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.startOver("Woke up", after: .seconds(5)) }
        }

        // Network changes come in bursts; only the last one counts. Tailscale reports
        // the same network over and over; that only checks the servers, it doesn't start over.
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let interfaces = path.availableInterfaces.map(\.name)
            Task { @MainActor in
                guard let self else { return }
                let key = NetworkKey.make(satisfied: satisfied, interfaces: interfaces)
                guard key != self.network else {
                    self.checkHealth()
                    return
                }
                self.network = key
                if satisfied {
                    self.startOver("Network changed (\(interfaces.joined(separator: ", ")))", after: .seconds(4))
                } else {
                    self.pendingNetworkChange?.cancel()
                    Log.info("No network")
                }
            }
        }
        monitor.start(queue: .main)

        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
                self?.connectAutomatically()
            }
        }
        healthTimer = Timer.scheduledTimer(withTimeInterval: Self.healthInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkHealth() }
        }
    }

    // MARK: Health

    /// How often servers with connected or waiting shares are checked.
    private static let healthInterval: TimeInterval = 10

    /// A quick knock on each server that has connected shares, or automatic shares waiting
    /// for it. A lost server gets its shares unmounted before the Finder asks; a waiting one
    /// connects as soon as it answers instead of after its waiting time.
    private func checkHealth() {
        guard !isChecking else { return }
        var targets: [(id: Server.ID, host: String, port: Int, connected: Bool)] = []
        for server in servers where !busy.contains(server.id) {
            guard let address = server.parsedAddress else { continue }
            let connected = shares(of: server).contains { state(of: $0).isConnected }
            let waits = shares(of: server).contains(where: isWaiting)
            if connected || waits {
                targets.append((server.id, address.host, address.port ?? 445, connected))
            } else {
                losses.forget(server.id)
            }
        }
        guard !targets.isEmpty else { return }
        isChecking = true
        let system = system
        Task { [weak self, targets] in
            let answers = await Blocking.run {
                targets.map { target in
                    let answered = if case .reachable = system.check(host: target.host, port: target.port, timeout: 3) { true } else { false }
                    return (target.id, target.connected, answered)
                }
            }
            self?.finishHealth(answers)
        }
    }

    private func finishHealth(_ answers: [(Server.ID, Bool, Bool)]) {
        isChecking = false
        for (id, connected, answered) in answers {
            guard let server = servers.first(where: { $0.id == id }) else { continue }
            if connected {
                if losses.record(answered: answered, for: id) { lost(server) }
            } else if answered && unreachable.contains(id) && !busy.contains(id) {
                Log.info("\(server.title) answers again")
                failures[id] = nil
                nextAttempt[id] = nil
                start(server, interactive: false)
            }
        }
    }

    /// The server stopped answering while shares were connected.
    private func lost(_ server: Server) {
        unreachable.insert(server.id)
        failures[server.id] = 1
        nextAttempt[server.id] = Date.now.addingTimeInterval(Backoff.delay(failures: 1))
        guard AppSettings.shared.disconnectsWhenLost else {
            Log.info("\(server.title) doesn't answer anymore")
            return
        }
        let connected = shares(of: server).compactMap { share -> (ServerShare, URL)? in
            if case .connected(let mountPoint) = state(of: share) { (share, mountPoint) } else { nil }
        }
        Log.info("\(server.title) doesn't answer anymore, disconnecting \(connected.count) shares")
        for (share, _) in connected { states[share.id] = .disconnected }
        // Busy until every share is gone; reconnecting earlier would mount "Share-1".
        busy.insert(server.id)
        let system = system
        Task { [weak self] in
            let results = await Blocking.run { connected.map { ($0.0, system.unmount($0.1)) } }
            self?.finishForcedUnmount(server.id, results: results)
        }
    }

    private func finishForcedUnmount(_ id: Server.ID, results: [(ServerShare, Int32)]) {
        defer { release(id) }
        for (share, code) in results {
            if code == 0 {
                Log.info("Disconnected \(share.name)")
            } else {
                Log.error("Disconnecting \(share.name) failed: \(String(cString: strerror(code)))")
            }
        }
        refresh()
    }
}
