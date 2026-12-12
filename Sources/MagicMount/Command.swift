import Foundation

/// A command line call, such as `magicmount connect nas`. Everything Settings and the
/// menu can do is a command too. Parsing is plain Swift, no packages.
enum Command: Equatable {
    case help
    case version
    case status(json: Bool)
    case connect(Target)
    case disconnect(Target)
    case findShares(server: String)
    case addServer(address: String, options: ServerOptions)
    case editServer(server: String, options: ServerOptions)
    case removeServer(String)
    case addShare(server: String, share: String)
    case removeShare(server: String, share: String)
    case setShareAutomatic(server: String, share: String, isOn: Bool)
    case listUsers
    /// The password comes through stdin or a prompt, never the arguments.
    case addUser(String)
    case setPassword(String)
    case removeUser(String)
    case importFile(String, parts: ConfigParts)
    case export(path: String?, parts: ConfigParts)
    case setting(Setting, Bool)
    case listSettings
    case showSettings(Tab)
    case diagnostics
    case log
    case finderSidebar(server: String, share: String)
    case checkForUpdates
    case quit

    enum Target: Equatable {
        case all
        case server(String)
        case share(server: String, share: String)
    }

    enum SignIn: Equatable {
        case macOS
        case guest
        case user(String)
    }

    struct ServerOptions: Equatable {
        var signIn: SignIn?
        var shares: [String] = []
        var connectAutomatically: Bool?
        var addsNewShares: Bool?
    }

    /// A Settings tab, as the command line names it.
    enum Tab: String, CaseIterable {
        case general, servers, users, about
    }

    enum Setting: String, CaseIterable {
        case menuBarIcon = "menu-bar-icon"
        case startAtLogin = "start-at-login"
        case disconnectOnQuit = "disconnect-on-quit"
        case disconnectWhenLost = "disconnect-when-lost"
        case autoUpdate = "auto-update"
    }

    /// Commands that need a password from the user.
    var needsPassword: Bool {
        switch self {
        case .addUser, .setPassword: true
        default: false
        }
    }

    /// The first words that make the binary act as a command line tool instead of the app.
    static let words: Set<String> = [
        "help", "--help", "-h", "version", "--version", "status", "list", "connect", "disconnect",
        "shares", "server", "share", "user", "users", "import", "export", "set", "settings",
        "diagnostics", "log", "sidebar", "update", "quit",
    ]

    struct ParseError: Error, Equatable, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func parse(_ arguments: [String]) throws -> Command {
        var args = arguments
        guard !args.isEmpty else { return .help }
        let word = args.removeFirst().lowercased()
        switch word {
        case "help", "--help", "-h":
            return .help
        case "version", "--version":
            return .version
        case "status", "list":
            let json = args.contains("--json")
            args.removeAll { $0 == "--json" }
            try none(args)
            return .status(json: json)
        case "connect":
            return .connect(try target(args))
        case "disconnect":
            return .disconnect(try target(args))
        case "shares":
            return .findShares(server: try one(args, "shares <server>"))
        case "server":
            return try server(args)
        case "share":
            return try share(args)
        case "user", "users":
            return try user(word == "users" && args.isEmpty ? ["list"] : args)
        case "import", "export":
            let parts = ConfigParts(flags: args, importing: word == "import")
            args.removeAll { ["--servers", "--settings", "--no-users"].contains($0) }
            if word == "import" {
                return .importFile(try one(args, "import [--servers] [--settings] <file.magicmount>"), parts: parts)
            }
            guard args.count <= 1 else { throw ParseError("Usage: magicmount export [--servers] [--settings] [--no-users] [file.magicmount]") }
            return .export(path: args.first, parts: parts)
        case "set":
            if args.isEmpty { return .listSettings }
            guard args.count == 2, let setting = Setting(rawValue: args[0].lowercased()) else {
                throw ParseError("Usage: magicmount set <\(Setting.allCases.map(\.rawValue).joined(separator: "|"))> <on|off>")
            }
            return .setting(setting, try flag(args[1]))
        case "settings":
            guard args.count <= 1 else { throw ParseError("Unexpected \u{201C}\(args[1])\u{201D}.") }
            guard let tab = Tab(rawValue: args.first?.lowercased() ?? "general") else {
                throw ParseError("Usage: magicmount settings [\(Tab.allCases.map(\.rawValue).joined(separator: "|"))]")
            }
            return .showSettings(tab)
        case "diagnostics":
            try none(args)
            return .diagnostics
        case "log":
            try none(args)
            return .log
        case "sidebar":
            guard args.count == 2 else { throw ParseError("Usage: magicmount sidebar <server> <share>") }
            return .finderSidebar(server: args[0], share: args[1])
        case "update":
            try none(args)
            return .checkForUpdates
        case "quit":
            try none(args)
            return .quit
        default:
            throw ParseError("Unknown command \u{201C}\(word)\u{201D}. Run magicmount help.")
        }
    }

    private static func target(_ args: [String]) throws -> Target {
        switch args.count {
        case 0: return .all
        case 1: return args[0] == "--all" ? .all : .server(args[0])
        case 2: return .share(server: args[0], share: args[1])
        default: throw ParseError("Usage: magicmount connect|disconnect [--all | <server> [<share>]]")
        }
    }

    private static func server(_ args: [String]) throws -> Command {
        guard let sub = args.first else { throw ParseError("Usage: magicmount server add|edit|remove …") }
        let rest = Array(args.dropFirst())
        switch sub.lowercased() {
        case "add":
            guard let address = rest.first, !address.hasPrefix("-") else {
                throw ParseError("Usage: magicmount server add <address> [--user NAME | --guest | --macos] [--share NAME]… [--auto on|off] [--add-new on|off]")
            }
            return .addServer(address: address, options: try options(Array(rest.dropFirst())))
        case "edit":
            guard let name = rest.first, !name.hasPrefix("-") else {
                throw ParseError("Usage: magicmount server edit <server> [--user NAME | --guest | --macos] [--auto on|off] [--add-new on|off]")
            }
            return .editServer(server: name, options: try options(Array(rest.dropFirst())))
        case "remove":
            return .removeServer(try one(rest, "server remove <server>"))
        default:
            throw ParseError("Unknown server command \u{201C}\(sub)\u{201D}. Use add, edit or remove.")
        }
    }

    private static func options(_ args: [String]) throws -> ServerOptions {
        var options = ServerOptions()
        var index = 0
        func value() throws -> String {
            index += 1
            guard index < args.count else { throw ParseError("\(args[index - 1]) needs a value.") }
            return args[index]
        }
        while index < args.count {
            switch args[index] {
            case "--user": options.signIn = .user(try value())
            case "--guest": options.signIn = .guest
            case "--macos": options.signIn = .macOS
            case "--share": options.shares.append(try value())
            case "--auto": options.connectAutomatically = try flag(try value())
            case "--add-new": options.addsNewShares = try flag(try value())
            default: throw ParseError("Unknown option \(args[index]).")
            }
            index += 1
        }
        return options
    }

    private static func share(_ args: [String]) throws -> Command {
        guard let sub = args.first else { throw ParseError("Usage: magicmount share add|remove|auto …") }
        let rest = Array(args.dropFirst())
        switch sub.lowercased() {
        case "add", "remove":
            guard rest.count == 2 else { throw ParseError("Usage: magicmount share \(sub) <server> <share>") }
            return sub.lowercased() == "add" ? .addShare(server: rest[0], share: rest[1]) : .removeShare(server: rest[0], share: rest[1])
        case "auto":
            guard rest.count == 3 else { throw ParseError("Usage: magicmount share auto <server> <share> <on|off>") }
            return .setShareAutomatic(server: rest[0], share: rest[1], isOn: try flag(rest[2]))
        default:
            throw ParseError("Unknown share command \u{201C}\(sub)\u{201D}. Use add, remove or auto.")
        }
    }

    private static func user(_ args: [String]) throws -> Command {
        guard let sub = args.first else { throw ParseError("Usage: magicmount user list|add|password|remove …") }
        let rest = Array(args.dropFirst())
        switch sub.lowercased() {
        case "list":
            try none(rest)
            return .listUsers
        case "add": return .addUser(try one(rest, "user add <name>"))
        case "password": return .setPassword(try one(rest, "user password <name>"))
        case "remove": return .removeUser(try one(rest, "user remove <name>"))
        default: throw ParseError("Unknown user command \u{201C}\(sub)\u{201D}. Use list, add, password or remove.")
        }
    }

    private static func one(_ args: [String], _ usage: String) throws -> String {
        guard args.count == 1 else { throw ParseError("Usage: magicmount \(usage)") }
        return args[0]
    }

    private static func none(_ args: [String]) throws {
        if let extra = args.first { throw ParseError("Unexpected \u{201C}\(extra)\u{201D}.") }
    }

    static func flag(_ text: String) throws -> Bool {
        switch text.lowercased() {
        case "on", "yes", "true", "1": return true
        case "off", "no", "false", "0": return false
        default: throw ParseError("Use on or off, not \u{201C}\(text)\u{201D}.")
        }
    }

    static let usage = """
    Magic Mount connects SMB shares and keeps them connected.

    Usage: magicmount <command>

      status [--json]                     Servers, shares and their state
      connect [--all | <server> [<share>]]
      disconnect [--all | <server> [<share>]]
      shares <server>                     List the shares a server offers

      server add <address> [options]      Options: --user NAME | --guest | --macos,
      server edit <server> [options]        --share NAME (repeatable), --auto on|off (Auto-Mount),
      server remove <server>                --add-new on|off
      share add <server> <share>
      share remove <server> <share>
      share auto <server> <share> on|off  Auto-Mount: connect this share on its own

      user list
      user add <name>                     Asks for the password (or reads it from stdin)
      user password <name>
      user remove <name>

      import [--servers] [--settings] <file.magicmount>
      export [--servers] [--settings] [--no-users] [file.magicmount]
                                          Without flags, both; without a file, prints the JSON.
                                          --no-users: each Mac enters its own user on import
      set                                 Shows the settings below
      set menu-bar-icon on|off
      set start-at-login on|off
      set disconnect-on-quit on|off
      set disconnect-when-lost on|off     Unmount when a server stops answering
      set auto-update on|off              Check for updates once a day

      sidebar <server> <share>            Help adding a share to the Finder sidebar
      diagnostics                         Prints what "Copy Diagnostics" copies
      log                                 Prints the path of the log file
      settings [general|servers|users|about]
                                          Opens Settings
      update                              Checks for a new version
      quit                                Quits Magic Mount
    """
}
