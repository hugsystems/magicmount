import AppKit

extension ShareStore {
    // MARK: Configuration files

    func exportServers(withUsers: Bool = true) -> [ConfigFile.Entry] {
        servers.map { server in
            var entry = ConfigFile.Entry(address: server.address)
            if let credential = credential(for: server) {
                entry.signIn = .user
                entry.user = withUsers ? credential.user : nil
                if withUsers, credential.isActiveDirectory {
                    entry.activeDirectory = true
                    entry.renewsTicket = credential.renewsTicket
                }
            } else {
                entry.signIn = server.needsUser ? .user : (server.signsInAsGuest ? .guest : .macOS)
                if withUsers && server.needsUser { entry.user = server.suggestedUser }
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
        var changed = Set<UUID>()
        for entry in entries {
            guard let parsed = ServerAddress(entry.address) else {
                result.skipped.append(entry.address)
                continue
            }
            let name = entry.user?.trimmingCharacters(in: .whitespaces) ?? ""
            let profiles = servers.filter { $0.parsedAddress?.key == parsed.key }
            let existing = profiles.first { profile in
                if profile.needsUser { return entry.signIn == .user && (profile.suggestedUser ?? "").caseInsensitiveCompare(name) == .orderedSame }
                switch entry.signIn {
                case .guest: return profile.signsInAsGuest
                case .macOS: return profile.credentialID == nil && !profile.signsInAsGuest
                case .user:
                    return !name.isEmpty && credential(for: profile)?.trimmedUser.caseInsensitiveCompare(name) == .orderedSame
                }
            }
            var server = existing ?? Server()
            let previousUser = existing.flatMap { credential(for: $0) }
            // A server already here keeps its address as typed; `NAS:445` is still `nas`.
            if existing == nil { server.address = entry.address }
            server.normalize()

            func ask(suggesting name: String? = nil) {
                // Keep the user this Mac already has for the server meanwhile.
                server.credentialID = previousUser?.id
                server.needsUser = previousUser == nil
                server.suggestedUser = name
                let label = profiles.isEmpty || (profiles.count == 1 && existing != nil) ? server.title : server.title + "#" + server.id.uuidString
                result.needUser.append(label)
                result.promptIDs[label] = server.id
                if let name { result.suggestedUsers[label] = name }
            }
            server.usesGuest = entry.signIn == .guest
            switch entry.signIn {
            case .guest, .macOS:
                server.credentialID = nil
                server.needsUser = false
            case .user where name.isEmpty:
                if previousUser == nil { ask() }
            case .user:
                let named = credential(named: name)
                if entry.activeDirectory == true, let named, !named.isActiveDirectory {
                    result.skipped.append(server.title)
                    continue
                }
                if let named, named.id == previousUser?.id {
                    server.credentialID = named.id
                } else if let named, hasPassword(named) || named.isActiveDirectory {
                    ask(suggesting: named.user)
                } else {
                    let credential = named ?? Credential(kind: entry.activeDirectory == true ? .kerberos : .password,
                                                         user: name, renewsTicket: entry.renewsTicket ?? true)
                    guard !credential.isActiveDirectory || credential.isComplete(password: "", hasSavedPassword: true) else {
                        result.skipped.append(server.title)
                        continue
                    }
                    if named == nil {
                        credentials.append(credential)
                        Log.info("Imported user")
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
            changed.insert(server.id)
            upsert(server)
            if existing == nil { result.added.append(server.title) } else { result.updated.append(server.title) }
        }
        persist()
        Log.info("Imported configuration: \(result.added.count) added, \(result.updated.count) updated")
        for server in servers where changed.contains(server.id) && !server.needsUser
            && !result.needPassword.contains(credential(for: server)?.user ?? "\u{0}") {
            start(server, interactive: false)
        }
        return result
    }

    // MARK: Saving

    private enum Key {
        static let servers = "servers"
        static let credentials = "credentials"
        static let noAccess = "noAccess"
    }

    /// Shares without access are remembered across launches, so they stay hidden
    /// while their server is out of reach and can't be asked again.
    func saveNoAccess() {
        defaults.set(states.filter { $0.value == .noAccess }.map(\.key).sorted(), forKey: Key.noAccess)
    }

    func loadNoAccess() {
        let saved = Set(defaults.stringArray(forKey: Key.noAccess) ?? [])
        for share in allShares where saved.contains(share.id) {
            states[share.id] = .noAccess
            paused.insert(share.id)
        }
    }

    func load() {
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

    func persist() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(servers) { defaults.set(data, forKey: Key.servers) }
        if let data = try? encoder.encode(credentials) { defaults.set(data, forKey: Key.credentials) }
    }
}
