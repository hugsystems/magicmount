import Foundation

/// The parts of a `.magicmount` file.
struct ConfigParts: OptionSet, Hashable {
    let rawValue: Int
    static let servers = ConfigParts(rawValue: 1)
    static let settings = ConfigParts(rawValue: 2)
    /// User names with the servers. Without them, each Mac enters its own user on import.
    static let users = ConfigParts(rawValue: 4)
    static let all: ConfigParts = [.servers, .settings, .users]

    init(rawValue: Int) { self.rawValue = rawValue }

    /// From `--servers` and `--settings`. Without either, an export takes everything and an
    /// import only the servers, so it doesn't switch settings like Open at Login unasked.
    init(flags: [String], importing: Bool = false) {
        self.init(rawValue: (flags.contains("--servers") ? 1 : 0) | (flags.contains("--settings") ? 2 : 0))
        if isEmpty { self = importing ? [.servers] : [.servers, .settings] }
        if contains(.servers) && !flags.contains("--no-users") { insert(.users) }
    }
}

/// A `.magicmount` file: servers, shares and user names, and the general settings, as JSON,
/// to move a setup to another Mac. Either part may be missing. Passwords never go in;
/// they stay in the keychain.
struct ConfigFile: Codable, Equatable {
    static let fileExtension = "magicmount"
    static let typeIdentifier = "systems.hug.magicmount.config"

    var format = "magicmount"
    private(set) var version: Int
    var servers: [Entry]? {
        didSet { version = Self.requiredVersion(for: servers) }
    }

    // 1.0.0 ignores unknown account fields but rejects files above version 1.
    private static func requiredVersion(for servers: [Entry]?) -> Int {
        let keys = (servers ?? []).compactMap { ServerAddress($0.address)?.key }
        if Set(keys).count != keys.count { return 3 }
        return servers?.contains { $0.activeDirectory == true } == true ? 2 : 1
    }

    var settings: Settings?

    /// Only what is set here changes on import.
    struct Settings: Codable, Equatable {
        var startAtLogin: Bool? = nil
        var disconnectOnQuit: Bool? = nil
        var showMenuBarIcon: Bool? = nil
        /// `system`, `de` or `en`.
        var language: String? = nil
    }

    struct Entry: Codable, Equatable {
        var address: String
        /// `macos`, `guest` or `user`.
        var signIn = SignIn.macOS
        var user: String?
        var activeDirectory: Bool?
        var renewsTicket: Bool?
        var shares: [String] = []
        var connectAutomatically = true
        /// Shares that connect on their own while `connectAutomatically` is off.
        var automaticShares: [String] = []
        var addsNewShares = true

        enum SignIn: String, Codable {
            case macOS = "macos"
            case guest
            case user
        }

        init(address: String) {
            self.address = address
        }

        /// "user" without a name: each Mac picks its own on import. An export without
        /// user names writes every server that way, so "macos" is a deliberate choice.
        var asksForUser: Bool {
            signIn == .user && (user ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        }

        enum CodingKeys: String, CodingKey {
            case address, signIn, user, activeDirectory, renewsTicket, shares, connectAutomatically, automaticShares, addsNewShares
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            address = try container.decode(String.self, forKey: .address)
            user = try container.decodeIfPresent(String.self, forKey: .user)
            activeDirectory = try container.decodeIfPresent(Bool.self, forKey: .activeDirectory)
            renewsTicket = try container.decodeIfPresent(Bool.self, forKey: .renewsTicket)
            let signIn = try container.decodeIfPresent(String.self, forKey: .signIn)
            self.signIn = signIn.flatMap(SignIn.init(rawValue:)) ?? (user == nil ? .macOS : .user)
            shares = try container.decodeIfPresent([String].self, forKey: .shares) ?? []
            connectAutomatically = try container.decodeIfPresent(Bool.self, forKey: .connectAutomatically) ?? true
            automaticShares = try container.decodeIfPresent([String].self, forKey: .automaticShares) ?? []
            addsNewShares = try container.decodeIfPresent(Bool.self, forKey: .addsNewShares) ?? true
        }
    }

    init(servers: [Entry]? = nil, settings: Settings? = nil) {
        version = Self.requiredVersion(for: servers)
        self.servers = servers
        self.settings = settings
    }

    enum CodingKeys: String, CodingKey {
        case format, version, servers, settings
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decodeIfPresent(String.self, forKey: .format) ?? "magicmount"
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        servers = try container.decodeIfPresent([Entry].self, forKey: .servers)
        settings = try container.decodeIfPresent(Settings.self, forKey: .settings)
        version = max(version, Self.requiredVersion(for: servers))
    }

    enum ReadError: LocalizedError {
        case notMagicMount
        case newerVersion

        var errorDescription: String? {
            switch self {
            case .notMagicMount: String(localized: "This isn't a Magic Mount configuration.")
            case .newerVersion: String(localized: "This configuration needs a newer version of Magic Mount.")
            }
        }
    }

    static func read(_ data: Data) throws -> ConfigFile {
        let file: ConfigFile
        do {
            file = try JSONDecoder().decode(ConfigFile.self, from: data)
        } catch {
            throw ReadError.notMagicMount
        }
        guard file.format == "magicmount" else { throw ReadError.notMagicMount }
        guard file.version <= 3 else { throw ReadError.newerVersion }
        return file
    }

    func data() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data()
    }
}

/// What an import changed.
struct ImportResult: Equatable {
    var added: [String] = []
    var updated: [String] = []
    /// Users that came without a password and need one before their servers connect.
    var needPassword: [String] = []
    /// Servers from a file without user names; they need one before they connect.
    var needUser: [String] = []
    /// A user name from the file, offered in the question, by server.
    var promptIDs: [String: UUID] = [:]
    var suggestedUsers: [String: String] = [:]
    /// Entries without a valid server address, left out.
    var skipped: [String] = []
    var settingsApplied = false
    /// The language changed; it takes effect after a restart.
    var languageChanged = false
    var loginItemError: String?

    var summary: String {
        var lines: [String] = []
        if !added.isEmpty {
            lines.append(String(localized: "Added: \(added.joined(separator: ", "))"))
        }
        if !updated.isEmpty {
            lines.append(String(localized: "Updated: \(updated.joined(separator: ", "))"))
        }
        if settingsApplied {
            lines.append(String(localized: "Settings applied."))
        }
        if let loginItemError {
            lines.append(String(localized: "Start at login couldn't be set: \(loginItemError)"))
        }
        if !skipped.isEmpty {
            lines.append(String(localized: "Not a server address: \(skipped.joined(separator: ", "))"))
        }
        if added.isEmpty && updated.isEmpty && !settingsApplied {
            lines.append(String(localized: "Nothing was imported."))
        }
        if !needUser.isEmpty {
            lines.append(String(localized: "No user yet for \(needUser.joined(separator: ", "))."))
        }
        if !needPassword.isEmpty {
            lines.append(String(localized: "Enter the password for \(needPassword.joined(separator: ", ")) in Settings > Users."))
        }
        return lines.joined(separator: "\n")
    }
}

extension ConfigFile.Entry {
    /// Only these shares. A server that loses some no longer takes new ones by itself.
    func keeping(_ chosen: Set<String>) -> Self {
        var entry = self
        entry.shares = shares.filter(chosen.contains)
        entry.automaticShares = automaticShares.filter(chosen.contains)
        if entry.shares.count < shares.count { entry.addsNewShares = false }
        return entry
    }
}

extension ConfigFile {
    func keepingProfiles(_ selection: [String: Set<String>]) -> ConfigFile {
        var file = self
        file.servers = servers?.enumerated().compactMap { index, entry in
            selection[String(index)].map { entry.keeping($0) }
        }
        return file
    }

    /// Only the chosen servers, by address, each with its chosen shares.
    func keeping(servers selection: [String: Set<String>]) -> ConfigFile {
        var file = self
        file.servers = servers?.compactMap { entry in selection[entry.address].map { entry.keeping($0) } }
        return file
    }
}
