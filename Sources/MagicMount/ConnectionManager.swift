import AppKit

extension ShareStore {
    func invalidate(_ id: UUID) {
        jobs[id]?.cancel()
        queued[id] = nil
        waitingForTicket[id] = nil
        lastDiscovery[id] = nil
        listed[id] = nil
        for share in allShares where share.serverID == id && state(of: share) == .connecting {
            states[share.id] = .disconnected
        }
    }

    // MARK: Connecting

    func connect(_ share: ServerShare) {
        paused.remove(share.id)
        guard let server = servers.first(where: { $0.id == share.serverID }) else { return }
        guard shares(of: server).contains(share) else { return }
        if let id = server.credentialID { block(id, false) }
        start(server, interactive: true, only: share)
    }

    func connectAll() {
        for user in credentials where !user.isActiveDirectory { block(user.id, false) }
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
        paused.insert(share.id)
        invalidate(share.serverID)
        await jobs[share.serverID]?.value
        refresh()
        guard let mount = managed[share.id] else { return true }
        let system = system
        let code = await Blocking.run {
            guard system.smbMounts().contains(mount) else { return Int32(0) }
            return system.unmount(mount.mountPoint)
        }
        refresh()
        if code != 0 { Log.error("Disconnecting \(share.name) failed: \(code)") }
        else { Log.info("Disconnected \(share.name)") }
        return code == 0 && managed[share.id] != mount
    }

    func stopAll() {
        for server in servers { stopped.insert(server.id); invalidate(server.id) }
        paused.formUnion(allShares.map(\.id))
    }

    func disconnectAll() {
        stopAll()
        Task { await disconnectAllNow() }
    }

    func disconnectAllNow() async {
        stopAll()
        for task in Array(jobs.values) { await task.value }
        refresh()
        for share in allShares where managed[share.id] != nil { await disconnectNow(share) }
    }

    /// Connects a whole server, as "Connect All" does for one server.
    func connect(_ server: Server) {
        if let id = server.credentialID { block(id, false) }
        for share in shares(of: server) { paused.remove(share.id) }
        start(server, interactive: true)
    }

    func isBusy(_ server: Server) -> Bool {
        busy.contains(server.id) || waitingForTicket[server.id] != nil
    }

    /// Runs from the timer, on wake and on network changes. Skips servers that wait.
    func connectAutomatically() {
        for user in credentials where user.isActiveDirectory { tickets.check(user, store: self) }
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
    func start(_ server: Server, interactive: Bool, only: ServerShare? = nil) {
        guard let address = server.parsedAddress, servers.contains(server) else { return }
        if interactive { stopped.remove(server.id) }
        guard !stopped.contains(server.id) else { return }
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
        guard interactive || (!server.needsUser && !pausedServers.contains(server.id)) else { return }
        if interactive {
            pausedServers.remove(server.id)
            rejectedPassword.remove(server.id)
            failures[server.id] = nil
            nextAttempt[server.id] = nil
        }
        let credential = credential(for: server)
        if let user = credential, user.isActiveDirectory,
           (tickets.states[user.id]?.ticket?.expires ?? .distantPast) <= Date.now {
            let previous = waitingForTicket[server.id]
            if previous?.interactive != true || interactive {
                let combined = previous?.interactive == true && previous?.only != only ? nil : only
                waitingForTicket[server.id] = TicketRequest(interactive: interactive, only: combined)
            }
            tickets.check(user, store: self)
            return
        }
        waitingForTicket[server.id] = nil
        let accountID = credential?.isActiveDirectory == false ? credential?.id : nil
        if let accountID, blocked(accountID) || probing.contains(accountID) {
            serverErrors[server.id] = .signIn
            if blocked(accountID) { block(accountID, true) }
            return
        }
        let guest = server.signsInAsGuest
        let discovers = only == nil && (interactive || server.usesAllShares
            && (lastDiscovery[server.id].map { -$0.timeIntervalSinceNow > Self.discoveryInterval } ?? true))
        busy.insert(server.id)
        Log.info("\(interactive ? "Connecting" : "Reconnecting") \(server.title)\(only.map { " (\($0.name))" } ?? "")")

        let system = system
        let previous = accountID.flatMap { accountJobs[$0] }
        let job = Task { [weak self] in
            defer { self?.release(server.id) }
            await previous?.value
            guard !Task.isCancelled else { return }
            if let accountID, self?.blocked(accountID) == true { self?.block(accountID, true); return }
            let password = await Blocking.run { credential?.isActiveDirectory == true ? nil : credential.flatMap { system.password(for: $0.id) } }
            guard !Task.isCancelled else { return }
            // No password from the keychain: an empty one would only cost a failed sign-in.
            if credential?.isActiveDirectory == false, (password ?? "").isEmpty {
                self?.finishSignInFailure(server.id, account: accountID)
                return
            }
            let answer = await Blocking.run { system.check(host: address.host, port: address.port ?? 445, timeout: 4) }
            guard !Task.isCancelled else { return }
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
                guard !Task.isCancelled else { return }
                if case .failure(.signIn) = found, credential?.isActiveDirectory == false {
                    self?.finishSignInFailure(server.id, account: accountID)
                    return
                }
            }
            guard let toMount = self?.sharesToMount(server.id, found: found, interactive: interactive, only: only) else { return }
            // Samba can return EAUTH for a forbidden tree after successful login.
            // Never rely on cached listings or a different profile for this distinction.
            var authorized = false
            if case .failure(.other) = found, !toMount.isEmpty,
               let credential, !credential.isActiveDirectory, let password {
                authorized = await Blocking.run { system.authorize(on: address, credential: credential, password: password) }
                guard !Task.isCancelled else { return }
            }
            let authenticatedShares: [String]
            if case .success(let names) = found { authenticatedShares = names } else { authenticatedShares = [] }
            for share in toMount {
                guard !Task.isCancelled, let url = share.url else { return }
                Log.info("Mounting \(url.absoluteString)")
                let before = system.smbMounts()
                let result = await Blocking.run {
                    system.mount(url, credential: credential, password: password, guest: guest,
                                  allowsUI: interactive && credential == nil && !guest)
                }
                if Task.isCancelled {
                    if result.succeeded, let point = result.mountPoint,
                       !before.contains(where: { $0.mountPoint.path == point.path }) {
                        await Blocking.run {
                            if system.smbMounts().contains(where: { $0.mountPoint.path == point.path && $0.sameTarget(url) &&
                                (credential == nil && !guest || $0.matches(url, credential: credential, guest: guest)) }) {
                                _ = system.unmount(point)
                            }
                        }
                    }
                    return
                }
                // Never claim a pre-existing volume even if NetFS returns success.
                let reused = result.mountPoint.map { point in before.contains { $0.mountPoint.path == point.path } } ?? false
                let checked = reused ? Mounter.Result(code: EEXIST, mountPoint: nil) : result
                let stop = self?.finishMount(share, result: checked, usedPassword: credential != nil && password != nil,
                                             account: accountID, authenticated: authorized || Server.list(authenticatedShares, contains: share.name)) ?? true
                if stop { break }
            }
            self?.finishJob(server.id)
        }
        jobs[server.id] = job
        if let accountID { accountJobs[accountID] = job }
    }

    /// Ends a server's job and starts what the user asked for meanwhile.
    func release(_ id: Server.ID) {
        jobs[id] = nil
        busy.remove(id)
        guard let next = queued.removeValue(forKey: id),
              let server = servers.first(where: { $0.id == id }) else { return }
        start(server, interactive: true, only: next)
    }

    func finishUnreachable(_ id: Server.ID, interactive: Bool, unknownHost: Bool) {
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
    func finishSignInFailure(_ id: Server.ID, account: UUID?) {
        unreachable.remove(id)
        if let account { block(account, true) }
        serverErrors[id] = .signIn
        pausedServers.insert(id)
        rejectedPassword.insert(id)
        Log.error("Stopped reconnecting \(servers.first { $0.id == id }?.title ?? ""): the password was rejected")
    }

    /// Takes in what the server listed and returns the shares still to mount.
    func sharesToMount(_ id: Server.ID, found: Result<[String], ConnectError>?,
                               interactive: Bool, only: ServerShare?) -> [ServerShare]? {
        guard var server = servers.first(where: { $0.id == id }) else {
            busy.remove(id)
            queued[id] = nil
            return nil
        }
        unreachable.remove(id)
        let refreshed: Bool
        if case .success = found { refreshed = true } else { refreshed = false }
        switch found {
        case .success(let names):
            lastDiscovery[id] = .now
            listed[id] = Set(names.map { $0.lowercased() })
            serverErrors[id] = nil
            server.merge(found: names)
            upsert(server, discovery: true)
            persist()
            // Recheck permissions without flashing denied shares in the menu.
            for share in shares(of: server) where state(of: share) == .noAccess {
                paused.remove(share.id)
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
            if let owned = managed[share.id], mounts.contains(owned), owned.sameTarget(url) {
                states[share.id] = .connected(owned.mountPoint)
                return false
            }
            if mounts.contains(where: { conflicts($0, with: server, url: url) }) {
                states[share.id] = .failed(.mountedElsewhere)
                return false
            }
            guard interactive || (!paused.contains(share.id) && server.connectsAutomatically(share.name)),
                  state(of: share) != .noAccess || interactive || (listed[id]?.contains(share.name.lowercased()) == true && refreshed) else { return false }
            if state(of: share) != .noAccess { states[share.id] = .connecting }
            return true
        }
    }

    /// Returns true when the job should stop, for example after a rejected password.
    func finishMount(_ share: ServerShare, result: Mounter.Result, usedPassword: Bool, account: UUID?, authenticated: Bool = false) -> Bool {
        // The server or share was removed meanwhile: stop the job.
        guard allShares.contains(share) else { return true }
        defer { saveNoAccess() }
        if result.succeeded, let url = share.url, let point = result.mountPoint,
           let mount = system.smbMounts().first(where: { $0.mountPoint.path == point.path && $0.sameTarget(url) }),
           !managed.values.contains(mount),
           let server = server(for: share),
           (server.credentialID == nil && !server.signsInAsGuest ||
            mount.matches(url, credential: credential(for: server), guest: server.signsInAsGuest)) {
            managed[share.id] = mount
            states[share.id] = .connected(point)
            Log.info("Connected \(share.name) at \(point.path)")
            return false
        }
        let error: ConnectError
        if result.succeeded { error = .mountedElsewhere }
        else if usedPassword && authenticated && result.code == EAUTH { error = .noAccess }
        else { error = Mounter.error(for: result.code, listed: wasListed(share)) }
        Log.error("Connecting \(share.name) failed with code \(result.code): \(error.code)")
        switch error {
        case .cancelled:
            states[share.id] = .disconnected
            paused.insert(share.id)
        case .noAccess:
            states[share.id] = .noAccess
            paused.insert(share.id)
        case .mountedElsewhere:
            states[share.id] = .failed(error)
        case .signIn where usedPassword:
            states[share.id] = .failed(error)
            if let account { block(account, true) }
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
    func wasListed(_ share: ServerShare) -> Bool {
        if let names = listed[share.serverID] { return names.contains(share.name.lowercased()) }
        guard let server = servers.first(where: { $0.id == share.serverID }) else { return false }
        return Server.list(server.known, contains: share.name)
    }

    func finishJob(_ id: Server.ID) {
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
}
