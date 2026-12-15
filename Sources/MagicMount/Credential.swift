import Foundation

/// A user account for servers. The password lives in the keychain, never here.
struct Credential: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        case password, kerberos
    }

    var id = UUID()
    var kind = Kind.password
    /// `name`, `DOMAIN\name` or `name@example.com`. For Active Directory `name@ad.example.com`.
    var user = ""
    /// Empty: automatic. Otherwise a domain for DNS discovery or a pinned host.
    var domainController = ""
    var useDomain = false
    var kdcArguments: [String] {
        useDomain || domainController.isEmpty ? [] : ["--kdc-hostname=" + domainController]
    }
    private var bindingTarget: String {
        useDomain && !domainController.isEmpty ? "domain:" + domainController : domainController
    }
    /// For Active Directory: gets a new ticket before the old one runs out.
    var renewsTicket = true
    var isActiveDirectory: Bool {
        get { kind == .kerberos }
        set { kind = newValue ? .kerberos : .password }
    }

    static func validHost(_ host: String) -> Bool {
        host.utf8.count <= 253 && host.components(separatedBy: ".").allSatisfy {
            !$0.isEmpty && $0.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-") &&
            $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    var trimmedUser: String {
        user.trimmingCharacters(in: .whitespaces)
    }

    /// Whether the editor may save it.
    func isComplete(password: String, hasSavedPassword: Bool) -> Bool {
        if isActiveDirectory {
            let parts = trimmedUser.components(separatedBy: "@")
            guard parts.count == 2, !parts[0].isEmpty, !trimmedUser.hasPrefix("-"),
                  !trimmedUser.contains(where: { $0.isWhitespace || $0.isNewline }),
                  !trimmedUser.contains(where: { "\\/:;".contains($0) }),
                  Self.validHost(parts[1]), domainController.isEmpty || (Self.validHost(domainController) &&
                    (!useDomain || (domainController.contains(".") && domainController.contains(where: { $0.isLetter }))))
            else { return false }
        }
        return !trimmedUser.isEmpty && (hasSavedPassword || !password.isEmpty)
    }

    /// smbutil wants `DOMAIN;name`.
    var smbutilUser: String {
        let user = trimmedUser
        if let slash = user.firstIndex(of: "\\") {
            return String(user[..<slash]) + ";" + String(user[user.index(after: slash)...])
        }
        if let at = user.lastIndex(of: "@") {
            return String(user[user.index(after: at)...]) + ";" + String(user[..<at])
        }
        return user
    }

    /// The name without domain, `name` from `name@example.com` or `DOMAIN\\name`.
    var shortName: String? {
        let user = trimmedUser
        if let at = user.lastIndex(of: "@") { return String(user[..<at]) }
        if let slash = user.lastIndex(of: "\\") { return String(user[user.index(after: slash)...]) }
        return nil
    }

    /// Kerberos wants the realm in capitals.
    var principal: String {
        let user = trimmedUser
        guard let at = user.lastIndex(of: "@") else { return user }
        return String(user[..<at]) + "@" + user[user.index(after: at)...].uppercased()
    }

    var realm: String {
        guard trimmedUser.contains("@") else { return "" }
        return principal.split(separator: "@").last.map(String.init) ?? ""
    }

    /// The sign-in name as an enterprise principal, `name@example.com@EXAMPLE.COM`.
    /// Only a ticket matching both the account and its realm may be used for SMB.
    var enterprisePrincipal: String {
        guard !realm.isEmpty else { return principal }
        if useDomain && !domainController.isEmpty { return trimmedUser + "@" + domainController.uppercased() }
        // A UPN suffix may be the parent of the AD DNS domain. Route only
        // to an explicitly configured controller in that DNS subtree.
        let domain = domainController.split(separator: ".").dropFirst().joined(separator: ".").uppercased()
        let target = Self.validHost(domainController) && domain.hasSuffix("." + realm) ? domain : realm
        return trimmedUser + "@" + target
    }

    // Local only: ConfigFile never accepts bindings from an import.
    struct Binding: Codable, Hashable {
        let login: String
        let controller: String
        let name: String
    }
    var binding: Binding?
    var effectivePrincipal: String {
        guard isActiveDirectory, let binding, binding.login == trimmedUser,
              binding.controller == bindingTarget else { return principal }
        return binding.name
    }

    mutating func bind(_ name: String) {
        binding = Binding(login: trimmedUser, controller: bindingTarget, name: name)
    }

    func matches(ticketPrincipal: String) -> Bool {
        isActiveDirectory && ticketPrincipal.contains("@") && effectivePrincipal.lowercased() == ticketPrincipal.lowercased()
    }
}

extension Credential {
    enum CodingKeys: String, CodingKey {
        case id, kind, user, domainController, useDomain, renewsTicket, binding
    }

    /// Unknown kinds, like the guest sign-in of 0.4.0, become user and password.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = (try? container.decodeIfPresent(Kind.self, forKey: .kind)) ?? .password
        user = try container.decodeIfPresent(String.self, forKey: .user) ?? ""
        domainController = try container.decodeIfPresent(String.self, forKey: .domainController) ?? ""
        useDomain = try container.decodeIfPresent(Bool.self, forKey: .useDomain) ?? false
        binding = try container.decodeIfPresent(Binding.self, forKey: .binding)
        renewsTicket = try container.decodeIfPresent(Bool.self, forKey: .renewsTicket) ?? true
    }
}
