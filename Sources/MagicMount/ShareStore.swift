import AppKit
import Network
import SystemConfiguration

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
    let tickets: TicketManager
    var ticketSystem: SystemServices { system }
    struct TicketRequest {
        let interactive: Bool
        let only: ServerShare?
    }
    var waitingForTicket: [UUID: TicketRequest] = [:]

    var isSigningIn: Bool { !waitingForTicket.isEmpty || tickets.states.values.contains(where: \.busy) }

    func confirm(_ account: Credential) {
        guard let index = credentials.firstIndex(where: { $0.id == account.id }) else { return }
        credentials[index] = account
        reconcileMounts(for: account)
        persist()
    }

    func resumeWaiting(_ user: Credential) {
        for server in servers(using: user) {
            if let request = waitingForTicket.removeValue(forKey: server.id) {
                start(server, interactive: request.interactive, only: request.only)
            }
        }
    }

    func ticketUnavailable(_ user: Credential, reason: String? = nil) {
        for server in servers(using: user) where waitingForTicket.removeValue(forKey: server.id) != nil {
            serverErrors[server.id] = .other(reason ?? String(localized: "Request a Kerberos ticket in Users first."))
        }
    }

    var servers: [Server] = []
    var credentials: [Credential] = []
    var states: [ServerShare.ID: ShareState] = [:]
    /// Why a server couldn't be used, shown in the menu.
    var serverErrors: [Server.ID: ConnectError] = [:]
    /// Servers that don't answer, usually because the Mac is on another network.
    var unreachable: Set<Server.ID> = []
    /// Servers with a job running.
    var busy: Set<Server.ID> = []

    /// Sheets shown in Settings.
    var editingServer: Server?
    var editingCredential: Credential?

    /// Shares that must not reconnect on their own: the user disconnected them,
    /// or the account may not open them.
    var paused: Set<ServerShare.ID> = []
    /// Servers whose password was rejected. Trying it again could lock the account.
    var pausedServers: Set<Server.ID> = []
    /// Servers whose password was rejected; the menu offers to change it.
    var rejectedPassword: Set<Server.ID> = []
    @ObservationIgnored var failures: [Server.ID: Int] = [:]
    @ObservationIgnored var nextAttempt: [Server.ID: Date] = [:]
    @ObservationIgnored var lastDiscovery: [Server.ID: Date] = [:]
    /// Share names each server listed last time, lowercased.
    @ObservationIgnored var listed: [Server.ID: Set<String>] = [:]
    /// What the user asked for while the server's job was running: the whole server
    /// (`nil`) or one share. Runs right after the job.
    @ObservationIgnored var queued: [Server.ID: ServerShare?] = [:]
    @ObservationIgnored var jobs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var accountJobs: [UUID: Task<Void, Never>] = [:]
    var stopped = Set<UUID>()
    var probing = Set<UUID>()

    @ObservationIgnored var pendingNetworkChange: Task<Void, Never>?
    /// The network last seen, to ignore the same network reported again.
    @ObservationIgnored var network: String?
    @ObservationIgnored var losses = LossTracker()
    @ObservationIgnored var isChecking = false
    @ObservationIgnored var healthTimer: Timer?

    @ObservationIgnored var changes: SCDynamicStore?
    @ObservationIgnored let monitor = NWPathMonitor()
    @ObservationIgnored var timer: Timer?
    @ObservationIgnored let defaults: UserDefaults
    /// Keychain, network and mounting; a fake in tests.
    nonisolated let system: SystemServices

    /// How often Magic Mount looks for new shares on a server.
    static let discoveryInterval: TimeInterval = 15 * 60

    init(defaults: UserDefaults = .standard, system: SystemServices = LiveSystem()) {
        self.defaults = defaults
        tickets = TicketManager(defaults: defaults)
        self.system = system
        load()
        loadNoAccess()
        for user in credentials where blocked(user.id) { block(user.id, true) }
        Log.info("Magic Mount \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") started with \(servers.count) servers")
        refresh()
        if system is LiveSystem { observeSystem() }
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

    func profiles(at address: String) -> [Server] {
        guard let key = ServerAddress(address)?.key else { return [] }
        return servers.filter { $0.parsedAddress?.key == key }
    }

    func duplicate(_ server: Server) -> Bool {
        profiles(at: server.address).contains {
            $0.id != server.id && $0.credentialID == server.credentialID &&
            $0.signsInAsGuest == server.signsInAsGuest && !$0.needsUser
        }
    }

    func profileName(_ server: Server) -> String {
        let user = credential(for: server)?.trimmedUser ?? (server.signsInAsGuest ? "Guest" : "macOS")
        return server.title + " · " + (server.needsUser ? "?" : user)
    }

    func server(named name: String) -> Server? {
        let parts = name.trimmingCharacters(in: .whitespaces).split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let address = parts.first else { return nil }
        let matches = profiles(at: String(address)).filter { server in
            guard parts.count == 2 else { return true }
            let selector = String(parts[1])
            return server.id.uuidString.caseInsensitiveCompare(selector) == .orderedSame ||
                credential(for: server)?.trimmedUser.caseInsensitiveCompare(selector) == .orderedSame
        }
        return matches.count == 1 ? matches.first : nil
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

    var managed: [ServerShare.ID: Volumes.Mount] = [:]
    // Retain provenance, not permission to disconnect, during an AD alias edit.
    var pendingIdentity: [ServerShare.ID: (account: UUID, mount: Volumes.Mount)] = [:]
    var externalMounts: [Volumes.Mount] = []

    // MARK: Editing servers

    func save(_ server: Server) {
        var server = server
        server.normalize()
        // Saved from the editor or the command line: the sign-in is a choice now.
        server.needsUser = false
        server.suggestedUser = nil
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
        invalidate(server.id)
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
        waitingForTicket[server.id] = nil
        queued[server.id] = nil
        losses.forget(server.id)
        persist()
        Log.info("Removed server \(server.title)")
    }

    /// Lists the shares for the editor without saving anything.
    /// `password` is one typed in the editor and not saved yet.
    func findShares(on server: Server, credential: Credential?, password: String?) async -> Result<[String], ConnectError> {
        var server = server
        server.normalize()
        guard let parsed = server.parsedAddress else { return .success([]) }
        let guest = server.signsInAsGuest
        let system = system
        let saved = password == nil && credential?.isActiveDirectory == false ? credential : nil
        if let saved {
            guard credentials.contains(saved), !blocked(saved.id), probing.insert(saved.id).inserted else { return .failure(.signIn) }
        }
        defer { if let saved { probing.remove(saved.id) } }
        if let saved {
            await accountJobs[saved.id]?.value
            guard !Task.isCancelled, credentials.contains(saved), !blocked(saved.id) else { return .failure(.signIn) }
        }
        let result: Result<[String], ConnectError> = await Blocking.run {
            let password = credential?.isActiveDirectory == true ? nil : password ?? credential.flatMap { system.password(for: $0.id) }
            if credential?.isActiveDirectory == false, (password ?? "").isEmpty { return .failure(.signIn) }
            switch system.check(host: parsed.host, port: parsed.port ?? 445, timeout: 4) {
            case .reachable: break
            case .unknownHost: return .failure(.unknownHost)
            case .unreachable: return .failure(.unreachable)
            }
            return system.shares(on: parsed, credential: credential, password: password, guest: guest)
        }
        if case .failure(.signIn) = result, let saved, credentials.contains(saved) { block(saved.id, true) }
        return result
    }

    /// Whether the keychain holds a password for this user.
    func hasPassword(_ credential: Credential) -> Bool {
        system.hasPassword(for: credential.id)
    }

    func upsert(_ server: Server, discovery: Bool = false) {
        var server = server
        if server.credentialID != nil || server.usesGuest { server.needsUser = false }
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            let old = servers[index]
            if !discovery && old != server {
                invalidate(server.id)
                if old.address != server.address || old.credentialID != server.credentialID || old.signsInAsGuest != server.signsInAsGuest {
                    for share in shares(of: old) { managed[share.id] = nil; states[share.id] = nil }
                    pausedServers.remove(server.id)
                    rejectedPassword.remove(server.id)
                }
            }
            servers[index] = server
        } else {
            servers.append(server)
        }
    }


}
