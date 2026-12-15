import AppKit

extension ShareStore {
    func block(_ id: UUID, _ blocked: Bool) {
        defaults.set(blocked, forKey: "smb.rejected." + id.uuidString)
        for server in servers where server.credentialID == id {
            if blocked {
                pausedServers.insert(server.id)
                rejectedPassword.insert(server.id)
                serverErrors[server.id] = .signIn
                queued[server.id] = nil
            } else {
                pausedServers.remove(server.id)
                rejectedPassword.remove(server.id)
                if serverErrors[server.id] == .signIn { serverErrors[server.id] = nil }
            }
        }
    }

    func blocked(_ id: UUID) -> Bool { defaults.bool(forKey: "smb.rejected." + id.uuidString) }
    // MARK: Editing users

    /// False when the keychain didn't take the password; nothing is saved then.
    @discardableResult
    func save(_ credential: Credential, password: String) -> Bool {
        if credential.isActiveDirectory, password.isEmpty, credentials.contains(credential) { return true }
        if !password.isEmpty,
           !system.setPassword(password, for: credential.id, label: Keychain.label(user: credential.user)) {
            Log.error("The keychain didn't save the password")
            return false
        }
        for server in servers(using: credential) {
            invalidate(server.id)
            if let old = self.credential(for: server), old.user != credential.user || old.kind != credential.kind || old.domainController != credential.domainController || old.useDomain != credential.useDomain {
                for share in shares(of: server) {
                    if old.isActiveDirectory && credential.isActiveDirectory {
                        if let mount = managed[share.id] { pendingIdentity[share.id] = (old.id, mount) }
                    } else { pendingIdentity[share.id] = nil }
                    managed[share.id] = nil
                    states[share.id] = nil
                }
            }
        }
        if !password.isEmpty { block(credential.id, false) }
        if let index = credentials.firstIndex(where: { $0.id == credential.id }) {
            credentials[index] = credential
        } else {
            credentials.append(credential)
        }
        persist()
        tickets.forget(credential.id, reset: !password.isEmpty)
        if credential.isActiveDirectory {
            tickets.check(credential, store: self, manual: !password.isEmpty)
            if !password.isEmpty {
                for server in servers(using: credential) where server.connectsAnyAutomatically && !server.needsUser {
                    start(server, interactive: false)
                }
            }
            return true
        }
        Log.info("Saved user")
        for server in servers(using: credential) {
            start(server, interactive: true)
        }
        return true
    }

    /// After an import: one user, new or already here, for these servers. Replaces `previous`,
    /// a name from the file, when it is left without servers.
    @discardableResult
    func signIn(_ name: String, password: String, servers ids: [UUID], replacing previous: String? = nil) -> Bool {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return false }
        let existing = credential(named: name)
        // An empty password is fine for a user whose password is already in the keychain.
        guard !password.isEmpty || existing.map(hasPassword) == true else { return false }
        let credential = existing ?? Credential(user: name)
        let targets = servers.filter { ids.contains($0.id) }
        let keys = targets.compactMap { $0.parsedAddress?.key }
        guard !ids.isEmpty, targets.count == Set(ids).count, Set(keys).count == targets.count,
              !servers.contains(where: { other in
                  !ids.contains(other.id) && other.credentialID == credential.id &&
                  keys.contains(other.parsedAddress?.key ?? "")
              }) else { return false }
        // The password first: when the keychain fails, nothing changes.
        if !password.isEmpty,
           !system.setPassword(password, for: credential.id, label: Keychain.label(user: credential.user)) {
            Log.error("The keychain didn't save the password")
            return false
        }
        if !password.isEmpty { block(credential.id, false) }
        if !credentials.contains(where: { $0.id == credential.id }) { credentials.append(credential) }
        for index in servers.indices where ids.contains(servers[index].id) {
            var profile = servers[index]
            profile.credentialID = credential.id
            profile.usesGuest = false
            profile.needsUser = false
            profile.suggestedUser = nil
            upsert(profile)
        }
        if let previous, let old = self.credential(named: previous), old.id != credential.id,
           servers(using: old).isEmpty, !hasPassword(old) {
            credentials.removeAll { $0.id == old.id }
        }
        if credential.isActiveDirectory {
            persist()
            if !password.isEmpty {
                tickets.forget(credential.id, reset: true)
                tickets.check(credential, store: self, manual: true)
            }
            for server in servers(using: credential) where ids.contains(server.id) {
                start(server, interactive: true)
            }
            return true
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
        ticketUnavailable(credential)
        tickets.forget(credential.id, reset: true)
        credentials.removeAll { $0.id == credential.id }
        for index in servers.indices where servers[index].credentialID == credential.id {
            invalidate(servers[index].id)
            for share in shares(of: servers[index]) { managed[share.id] = nil; states[share.id] = nil }
            // Not silently on to the macOS sign-in: the user picks a new one.
            servers[index].credentialID = nil
            servers[index].needsUser = true
        }
        block(credential.id, false)
        system.deletePassword(for: credential.id)
        persist()
        Log.info("Removed user")
    }
}
