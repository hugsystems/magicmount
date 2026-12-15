import AppKit

extension ShareStore {

    func reconcileMounts(for account: Credential) {
        guard !pendingIdentity.isEmpty else { return }
        let mounts = system.smbMounts()
        for server in servers(using: account) {
            for share in shares(of: server) {
                guard let pending = pendingIdentity[share.id], pending.account == account.id else { continue }
                pendingIdentity[share.id] = nil
                guard managed[share.id] == nil, !managed.values.contains(pending.mount), let url = share.url, mounts.contains(pending.mount),
                      pending.mount.matches(url, credential: account, guest: false) else { continue }
                managed[share.id] = pending.mount
            }
        }
        refresh()
    }

    // Only an explicit account can request an independent session. Unknown
    // identities and Finder mounts for the same account remain protected.
    func conflicts(_ mount: Volumes.Mount, with server: Server, url: URL) -> Bool {
        guard mount.sameTarget(url) else { return false }
        guard let user = mount.user, !user.isEmpty, let account = credential(for: server) else { return true }
        return mount.matchesAccount(account)
    }

    func refresh() {
        let mounts = system.smbMounts()
        for share in allShares {
            guard let url = share.url else { continue }
            if let owned = managed[share.id], mounts.contains(owned), owned.sameTarget(url) {
                states[share.id] = .connected(owned.mountPoint)
            } else {
                managed[share.id] = nil
                if state(of: share).isConnected || state(of: share) == .failed(.mountedElsewhere) {
                    states[share.id] = .disconnected
                }
                if let server = server(for: share), mounts.contains(where: { conflicts($0, with: server, url: url) }) {
                    states[share.id] = .failed(.mountedElsewhere)
                }
            }
        }
        pendingIdentity = pendingIdentity.filter { id, pending in
            mounts.contains(pending.mount) && managed[id] == nil &&
                servers.contains { $0.credentialID == pending.account && shares(of: $0).contains { $0.id == id } }
        }
        managed = managed.filter { id, _ in allShares.contains { $0.id == id } }
        externalMounts = mounts.filter { !managed.values.contains($0) }
    }

    @discardableResult
    func adopt(_ mount: Volumes.Mount, credential: Credential?) -> Bool {
        refresh()
        guard externalMounts.contains(mount) else { return false }
        let host = mount.host.contains(":") ? "[\(mount.host)]" : mount.host
        let address = host + (mount.port.map { ":\($0)" } ?? "")
        guard let parsed = ServerAddress(address), let url = parsed.url(share: mount.share),
              mount.sameTarget(url) else { return false }
        if let credential {
            guard credentials.contains(credential), mount.matchesAccount(credential) else { return false }
        }
        let guest = mount.user?.lowercased() == "guest"
        var server = profiles(at: address).first { $0.credentialID == credential?.id && $0.signsInAsGuest == guest } ??
            Server(address: address, credentialID: credential?.id, usesGuest: guest, usesAllShares: false)
        guard !isBusy(server), server.credentialID == credential?.id, server.signsInAsGuest == guest,
              !server.needsUser else { return false }
        if !server.isChosen(mount.share) { server.setChosen(true, share: mount.share) }
        guard let share = shares(of: server).first(where: { $0.name.lowercased() == mount.share.lowercased() }),
              managed[share.id] == nil else { return false }
        upsert(server)
        managed[share.id] = mount
        paused.remove(share.id)
        refresh()
        saveNoAccess()
        persist()
        return state(of: share).isConnected
    }
}
