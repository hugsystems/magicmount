import Foundation

/// Everything the store asks of the system: the keychain, the network, smbutil and NetFS.
/// The app uses `LiveSystem`; tests hand the store a fake.
protocol SystemServices: Sendable {
    func tickets() -> [KerberosTicket]
    func signIn(_ user: Credential, password: String, cancelled: Locked<Bool>) -> Result<String, Kerberos.Failure>
    func password(for id: UUID) -> String?
    func hasPassword(for id: UUID) -> Bool
    func setPassword(_ password: String, for id: UUID, label: String) -> Bool
    func deletePassword(for id: UUID)
    /// The calls below block, so the store runs them through `Blocking.run`.
    func check(host: String, port: Int, timeout: TimeInterval) -> Reachability.Answer
    func authorize(on address: ServerAddress, credential: Credential, password: String) -> Bool
    func shares(on address: ServerAddress, credential: Credential?, password: String?,
                guest: Bool) -> Result<[String], ConnectError>
    func mount(_ url: URL, credential: Credential?, password: String?, guest: Bool,
               allowsUI: Bool) -> Mounter.Result
    func smbMounts() -> [Volumes.Mount]
    /// Never force a busy volume off. Returns 0 or an errno.
    func unmount(_ mountPoint: URL) -> Int32
}

struct LiveSystem: SystemServices {
    func authorize(on address: ServerAddress, credential: Credential, password: String) -> Bool {
        Discovery.authorize(on: address, credential: credential, password: password)
    }

    func password(for id: UUID) -> String? { Keychain.password(for: id) }
    func hasPassword(for id: UUID) -> Bool { Keychain.hasPassword(for: id) }
    func setPassword(_ password: String, for id: UUID, label: String) -> Bool {
        Keychain.setPassword(password, for: id, label: label)
    }
    func deletePassword(for id: UUID) { Keychain.deletePassword(for: id) }

    func check(host: String, port: Int, timeout: TimeInterval) -> Reachability.Answer {
        Reachability.check(host: host, port: port, timeout: timeout)
    }

    func shares(on address: ServerAddress, credential: Credential?, password: String?,
                guest: Bool) -> Result<[String], ConnectError> {
        Discovery.shares(on: address, credential: credential, password: password, guest: guest)
    }

    func mount(_ url: URL, credential: Credential?, password: String?, guest: Bool,
               allowsUI: Bool) -> Mounter.Result {
        Mounter.mount(url, credential: credential, password: password, guest: guest, allowsUI: allowsUI)
    }

    func smbMounts() -> [Volumes.Mount] { Volumes.smbMounts() }

    func unmount(_ mountPoint: URL) -> Int32 { SafeUnmount.run(mountPoint) }
}

extension SystemServices {
    func tickets() -> [KerberosTicket] { Kerberos.tickets() }
    func signIn(_ user: Credential, password: String, cancelled: Locked<Bool>) -> Result<String, Kerberos.Failure> {
        Kerberos.signIn(user, password: password, cancelled: cancelled)
    }
}
