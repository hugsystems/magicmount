import Foundation

/// Where a server lives. Accepts `server`, `server/share`, `\\server\share` (Windows)
/// and `smb://server/share`. IPv6 addresses work bare (`fd7a::1`) or in brackets,
/// which a port needs (`[fd7a::1]:445`).
struct ServerAddress: Equatable {
    var scheme = "smb"
    var host = ""
    var port: Int?
    /// The share, and maybe a folder in it, if the address names one.
    var path = ""

    init?(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        if let range = text.range(of: "://") {
            scheme = text[..<range.lowerBound].lowercased()
            text = String(text[range.upperBound...])
        }
        let parts = text.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/", maxSplits: 1).map(String.init)
        guard let authority = parts.first else { return nil }

        // Drop an inline user ("user@server"); sign-in has its own setting.
        let hostAndPort = authority.split(separator: "@").last.map(String.init) ?? ""
        var portText: String?
        if hostAndPort.hasPrefix("[") {
            guard let close = hostAndPort.firstIndex(of: "]") else { return nil }
            host = String(hostAndPort[hostAndPort.index(after: hostAndPort.startIndex)..<close])
            let rest = hostAndPort[hostAndPort.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                portText = String(rest.dropFirst())
            }
        } else if hostAndPort.filter({ $0 == ":" }).count > 1 {
            // More than one colon: a bare IPv6 address, which can't carry a port.
            host = hostAndPort
        } else {
            let pieces = hostAndPort.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            host = pieces[0]
            if pieces.count == 2 { portText = pieces[1] }
        }
        guard !host.isEmpty else { return nil }
        if host.contains(":") {
            // Only a real IPv6 address, maybe with a zone like `%en0`.
            let bare = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
            var parsed = in6_addr()
            guard inet_pton(AF_INET6, bare, &parsed) == 1 else { return nil }
        } else {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
            guard host.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        }
        if let portText {
            guard let port = Int(portText), (1...65535).contains(port) else { return nil }
            self.port = port
        }
        if parts.count == 2 {
            path = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
    }

    /// Whether the host is an IPv6 address, which needs brackets next to a port or in a URL.
    var isIPv6: Bool { host.contains(":") }

    /// The host as it goes into a URL or `//host/share`.
    var urlHost: String { isIPv6 ? "[\(host)]" : host }

    /// The host, with the port when it isn't the usual one.
    var title: String {
        port.map { $0 == 445 ? host : "\(urlHost):\($0)" } ?? host
    }

    /// Host and port as the user can type them again; brackets only where a port needs them.
    var authority: String {
        port.map { "\(urlHost):\($0)" } ?? host
    }

    /// `nas` and `NAS:445` are one server, `nas:8445` is another.
    var key: String {
        title.lowercased()
    }

    func url(share: String) -> URL? {
        guard !share.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        if isIPv6 {
            // A zone like `%en0` is written `%25en0` in a URL.
            components.percentEncodedHost = "[" + host.replacingOccurrences(of: "%", with: "%25") + "]"
        } else {
            components.host = host
        }
        components.port = port
        components.path = share.hasPrefix("/") ? share : "/" + share
        return components.url
    }
}

/// A server the user added. Magic Mount finds its shares and connects the chosen ones.
struct Server: Codable, Identifiable, Hashable {
    var id = UUID()
    /// Host name or IP address, maybe with a port.
    var address = ""
    var credentialID: Credential.ID?
    /// Sign in as guest. Only counts without a user.
    var usesGuest = false
    /// Shares to connect, by their name on the server.
    var chosen: [String] = []
    /// Every share Magic Mount has seen there, so it can tell which ones are new.
    var known: [String] = []
    /// Shares the server itself listed. Only these go away when it stops listing them;
    /// hidden shares added by name never show in a listing.
    var listed: [String] = []
    /// Use every share, new ones included. Off: only those in `chosen`.
    var usesAllShares = true
    /// Every chosen share connects on its own. Off: only those in `autoShares`.
    var connectsAllAutomatically = true
    /// Chosen shares that connect on their own and reconnect after network changes.
    var autoShares: [String] = []
    /// Came from a file without a user and none was chosen yet. Doesn't connect on its own.
    var needsUser = false
    var suggestedUser: String? = nil

    /// Magic Mount speaks SMB only, whatever scheme was pasted.
    var parsedAddress: ServerAddress? {
        guard var parsed = ServerAddress(address) else { return nil }
        parsed.scheme = "smb"
        return parsed
    }

    var title: String {
        parsedAddress?.title ?? address
    }

    /// Whether this share connects and reconnects on its own.
    func connectsAutomatically(_ share: String) -> Bool {
        Self.list(chosen, contains: share) && (connectsAllAutomatically || Self.list(autoShares, contains: share))
    }

    var connectsAnyAutomatically: Bool {
        (usesAllShares && chosen.isEmpty && connectsAllAutomatically) || chosen.contains(where: connectsAutomatically)
    }

    /// New shares connect automatically unless a chosen share is set to manual.
    var newSharesConnectAutomatically: Bool {
        connectsAllAutomatically || (!chosen.isEmpty && chosen.allSatisfy(connectsAutomatically))
    }

    func isChosen(_ share: String) -> Bool {
        Self.list(chosen, contains: share)
    }

    /// Setting one share to manual ends "all automatic".
    mutating func setAutomatic(_ isOn: Bool, share: String) {
        if !isOn, isChosen(share), connectsAllAutomatically {
            connectsAllAutomatically = false
            autoShares = chosen
        }
        markAutomatic(isOn, share: share)
    }

    private mutating func markAutomatic(_ isOn: Bool, share: String) {
        autoShares.removeAll { $0.caseInsensitiveCompare(share) == .orderedSame }
        if isOn { autoShares.append(share) }
    }

    /// Choosing a share makes it automatic too, unless others are manual. Dropping
    /// one ends "use all".
    mutating func setChosen(_ isOn: Bool, share: String) {
        let automatic = newSharesConnectAutomatically
        if !isOn { usesAllShares = false }
        chosen.removeAll { $0.caseInsensitiveCompare(share) == .orderedSame }
        if isOn { chosen.append(share) }
        markAutomatic(isOn && automatic, share: share)
    }

    /// The server's "Use" checkbox. On chooses every share; off leaves each as it is.
    mutating func setUsesAll(_ isOn: Bool, names: [String]) {
        if isOn {
            for name in names where !isChosen(name) { setChosen(true, share: name) }
        }
        usesAllShares = isOn
    }

    /// The server's "Auto-Mount" checkbox. Off leaves each share as it is.
    mutating func setAllAutomatic(_ isOn: Bool) {
        connectsAllAutomatically = isOn
        if isOn { autoShares = chosen }
    }

    /// Guest access, unless a user is set.
    var signsInAsGuest: Bool {
        usesGuest && credentialID == nil
    }

    /// Takes the share out of pasted addresses like `smb://pc1/Media` or `\\pc1\Media`.
    mutating func normalize() {
        address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = ServerAddress(address) else { return }
        address = parsed.authority
        if !parsed.path.isEmpty, !Self.list(chosen, contains: parsed.path) {
            setChosen(true, share: parsed.path)
        }
    }

    /// Remembers shares the server listed. With `usesAllShares` on, new ones are
    /// chosen and ones it listed before but no longer does are dropped.
    mutating func merge(found: [String]) {
        for name in found where !Self.list(known, contains: name) {
            known.append(name)
            if usesAllShares, !Self.list(chosen, contains: name) {
                setChosen(true, share: name)
            }
        }
        // An empty list is more likely a hiccup than a server without shares.
        if usesAllShares, !found.isEmpty {
            let gone = listed.filter { !Self.list(found, contains: $0) }
            for name in gone {
                let isName = { (other: String) in other.caseInsensitiveCompare(name) == .orderedSame }
                chosen.removeAll(where: isName)
                known.removeAll(where: isName)
                autoShares.removeAll(where: isName)
            }
        }
        listed = found
    }

    /// Share names are case insensitive on SMB.
    static func list(_ names: [String], contains name: String) -> Bool {
        names.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }
}

extension Server {
    enum CodingKeys: String, CodingKey {
        case id, address, credentialID, usesGuest, chosen, known, listed, usesAllShares, connectsAllAutomatically, autoShares, needsUser, suggestedUser
    }

    /// Missing fields get their defaults, so a hand-written or partial file still loads.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        address = try container.decodeIfPresent(String.self, forKey: .address) ?? ""
        credentialID = try container.decodeIfPresent(UUID.self, forKey: .credentialID)
        usesGuest = try container.decodeIfPresent(Bool.self, forKey: .usesGuest) ?? false
        chosen = try container.decodeIfPresent([String].self, forKey: .chosen) ?? []
        known = try container.decodeIfPresent([String].self, forKey: .known) ?? []
        listed = try container.decodeIfPresent([String].self, forKey: .listed) ?? []
        usesAllShares = try container.decodeIfPresent(Bool.self, forKey: .usesAllShares) ?? true
        connectsAllAutomatically = try container.decodeIfPresent(Bool.self, forKey: .connectsAllAutomatically) ?? true
        autoShares = connectsAllAutomatically ? chosen
            : try container.decodeIfPresent([String].self, forKey: .autoShares) ?? []
        suggestedUser = try container.decodeIfPresent(String.self, forKey: .suggestedUser)
        needsUser = try container.decodeIfPresent(Bool.self, forKey: .needsUser) ?? false
    }
}
