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
    var version = 1
    var servers: [Entry]?
    var settings: Settings?

    /// Only what is set here changes on import.
    struct Settings: Codable, Equatable {
        var startAtLogin: Bool? = nil
        var disconnectOnQuit: Bool? = nil
        var disconnectWhenLost: Bool? = nil
        var showMenuBarIcon: Bool? = nil
        /// `system`, `de` or `en`.
        var language: String? = nil
    }

    struct Entry: Codable, Equatable {
        var address: String
        /// `macos`, `guest` or `user`.
        var signIn = SignIn.macOS
        var user: String?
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
            case address, signIn, user, shares, connectAutomatically, automaticShares, addsNewShares
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            address = try container.decode(String.self, forKey: .address)
            user = try container.decodeIfPresent(String.self, forKey: .user)
            let signIn = try container.decodeIfPresent(String.self, forKey: .signIn)
            self.signIn = signIn.flatMap(SignIn.init(rawValue:)) ?? (user == nil ? .macOS : .user)
            shares = try container.decodeIfPresent([String].self, forKey: .shares) ?? []
            connectAutomatically = try container.decodeIfPresent(Bool.self, forKey: .connectAutomatically) ?? true
            automaticShares = try container.decodeIfPresent([String].self, forKey: .automaticShares) ?? []
            addsNewShares = try container.decodeIfPresent(Bool.self, forKey: .addsNewShares) ?? true
        }
    }

    init(servers: [Entry]? = nil, settings: Settings? = nil) {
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
        guard file.version <= 1 else { throw ReadError.newerVersion }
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
    /// Only the chosen servers, by address, each with its chosen shares.
    func keeping(servers selection: [String: Set<String>]) -> ConfigFile {
        var file = self
        file.servers = servers?.compactMap { entry in selection[entry.address].map { entry.keeping($0) } }
        return file
    }
}
