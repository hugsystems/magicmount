import Foundation

extension Volumes.Mount {
    /// With automatic macOS sign-in we don't know the intended account.
    /// Only the store can establish ownership from a mount it recorded.
    func matches(_ url: URL, credential: Credential?, guest: Bool) -> Bool {
        guard sameTarget(url) else { return false }
        if guest { return credential == nil && user?.lowercased() == "guest" }
        guard let credential else { return false }
        return matchesAccount(credential)
    }

    func matchesAccount(_ credential: Credential) -> Bool {
        guard let user, user.lowercased() != "guest", let actual = Self.account(user) else { return false }
        let expected = credential.isActiveDirectory ? credential.effectivePrincipal : credential.trimmedUser
        if credential.isActiveDirectory && !expected.contains("@") { return false }
        return actual == Self.account(expected)
    }

    /// SMB accepts DOMAIN;name, DOMAIN\name and name@domain. Never strip or abbreviate a realm.
    private static func account(_ user: String) -> String? {
        let parts = user.lowercased().components(separatedBy: CharacterSet(charactersIn: ";\\@"))
        guard parts.count <= 2, !parts.contains("") else { return nil }
        return user.contains("@") ? parts.reversed().joined(separator: ";") : parts.joined(separator: ";")
    }
}
