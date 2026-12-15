import AppKit
import Network
import SystemConfiguration

extension ShareStore {
    // MARK: Background reconnect

    /// A new network or waking up: servers may answer again, so waiting starts over.
    func startOver(_ reason: String, after delay: Duration) {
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

    func observeSystem() {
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
        // Roaming can leave the NWPath interface list unchanged. No location access or SSID needed.
        let event = Notification.Name("MagicMount.localNetworkChanged")
        NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.startOver("Network changed", after: .seconds(4)) }
        }
        changes = SCDynamicStoreCreate(nil, "Magic Mount" as CFString, { _, _, _ in
            NotificationCenter.default.post(name: Notification.Name("MagicMount.localNetworkChanged"), object: nil)
        }, nil)
        if let changes {
            let paths = ["State:/Network/Interface/en[0-9]+/(IPv4|IPv6|AirPort|Link)",
                         "State:/Network/Global/(IPv4|IPv6)"]
            SCDynamicStoreSetNotificationKeys(changes, nil, paths as CFArray)
            SCDynamicStoreSetDispatchQueue(changes, .main)
        }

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
    /// for it. Leave existing mounts to Finder. A waiting server
    /// connects as soon as it answers instead of after its waiting time.
    func checkHealth() {
        guard !isChecking else { return }
        var targets: [(id: Server.ID, host: String, port: Int, connected: Bool)] = []
        for server in servers where !busy.contains(server.id) {
            guard let address = server.parsedAddress else { continue }
            let connected = shares(of: server).contains { state(of: $0).isConnected }
            let waits = shares(of: server).contains(where: isWaiting) || (server.chosen.isEmpty && server.connectsAnyAutomatically && unreachable.contains(server.id))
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
            let answers = await withTaskGroup(of: (UUID, Bool, Bool).self) { group in
                var results: [(UUID, Bool, Bool)] = []
                for (index, target) in targets.enumerated() {
                    if index >= 4, let done = await group.next() { results.append(done) }
                    group.addTask {
                        await Blocking.run {
                            let reply = system.check(host: target.host, port: target.port, timeout: 3)
                            if case .reachable = reply { return (target.id, target.connected, true) }
                            return (target.id, target.connected, false)
                        }
                    }
                }
                for await result in group { results.append(result) }
                return results
            }
            guard let self else { return }
            let current = answers.filter { answer in
                guard let target = targets.first(where: { $0.id == answer.0 }),
                      let address = self.servers.first(where: { $0.id == answer.0 })?.parsedAddress else { return false }
                return target.host == address.host && target.port == (address.port ?? 445)
            }
            self.finishHealth(current)
        }
    }

    func finishHealth(_ answers: [(Server.ID, Bool, Bool)]) {
        isChecking = false
        for (id, connected, answered) in answers {
            guard let server = servers.first(where: { $0.id == id }) else { continue }
            if connected {
                if losses.record(answered: answered, for: id) { lost(server) }
                if answered, unreachable.remove(id) != nil {
                    failures[id] = nil
                    nextAttempt[id] = nil
                    if serverErrors[id] == .unreachable { serverErrors[id] = nil }
                }
            } else if answered && unreachable.contains(id) && !busy.contains(id) {
                Log.info("\(server.title) answers again")
                failures[id] = nil
                nextAttempt[id] = nil
                start(server, interactive: false)
            }
        }
    }

    /// The server stopped answering while shares were connected.
    func lost(_ server: Server) {
        unreachable.insert(server.id)
        failures[server.id] = 1
        nextAttempt[server.id] = Date.now.addingTimeInterval(Backoff.delay(failures: 1))
        Log.info("\(server.title) doesn't answer anymore")
    }
}
