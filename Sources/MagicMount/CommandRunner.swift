import AppKit
import ServiceManagement

/// Runs command line requests inside the app, with the same store the menu uses.
@MainActor
struct CommandRunner {
    let store: ShareStore
    let settings: AppSettings
    let showSettings: (SettingsTab) -> Void
    let applyMenuBarIcon: () -> Void
    var checkForUpdates: () -> Void = {}

    struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    func run(_ request: CLI.Request) async -> CLI.Response {
        do {
            let command = try Command.parse(request.arguments)
            let output = try await run(command, password: request.password, directory: request.directory)
            return CLI.Response(output: output, status: CLI.Exit.ok)
        } catch let error as Failure {
            return CLI.Response(output: "magicmount: \(error.message)", status: CLI.Exit.failed)
        } catch let error as Command.ParseError {
            return CLI.Response(output: "magicmount: \(error)", status: CLI.Exit.usage)
        } catch {
            return CLI.Response(output: "magicmount: \(error)", status: CLI.Exit.failed)
        }
    }

    private func run(_ command: Command, password: String?, directory: String? = nil) async throws -> String {
        switch command {
        case .help:
            return Command.usage
        case .version:
            let info = Bundle.main.infoDictionary ?? [:]
            return "Magic Mount \(info["CFBundleShortVersionString"] as? String ?? "?")"
        case .status(let json):
            store.refresh()
            return json ? statusJSON() : statusText()

        case .connect(let target):
            store.refresh()
            let servers = try resolve(target)
            switch target {
            case .share(_, let name):
                let share = try share(named: name, on: servers[0])
                store.connect(share)
            default:
                servers.forEach(store.connect)
            }
            await waitForJobs(servers)
            return try report(target, servers)

        case .disconnect(let target):
            store.refresh()
            let servers = try resolve(target)
            var shares: [ServerShare] = []
            if case .share(_, let name) = target {
                shares = [try share(named: name, on: servers[0])]
            } else {
                shares = servers.flatMap(store.shares(of:))
            }
            var refused: [String] = []
            for share in shares where store.state(of: share).isConnected {
                if !(await store.disconnectNow(share)) { refused.append(share.name) }
            }
            if !refused.isEmpty { throw Failure("Couldn't disconnect \(refused.joined(separator: ", ")). Is a file still open?") }
            return try report(target, servers)

        case .findShares(let name):
            let server = try server(name)
            let result = await store.findShares(on: server, credential: store.credential(for: server), password: nil)
            switch result {
            case .success(let names): return names.isEmpty ? "No shares" : names.joined(separator: "\n")
            case .failure(let error): throw Failure(error.message)
            }

        case .addServer(let address, let options):
            guard ServerAddress(address) != nil else { throw Failure("\u{201C}\(address)\u{201D} isn't a server address.") }
            if let existing = store.server(named: address) {
                throw Failure("\(existing.title) is already there. Use magicmount server edit.")
            }
            var server = Server()
            server.address = address
            // Like the editor: the user the most recently added server uses, or the last one added.
            if options.signIn == nil {
                server.credentialID = store.servers.last(where: { $0.credentialID != nil })?.credentialID
                    ?? store.credentials.last?.id
            }
            try apply(options, to: &server)
            if options.shares.isEmpty {
                // Like the editor: list the shares and choose them all.
                if case .success(let names) = await store.findShares(on: server, credential: store.credential(for: server), password: nil) {
                    server.merge(found: names)
                }
            }
            store.save(server)
            await waitForJobs([server])
            return "Added \(server.title)\n" + statusText(only: store.servers.first { $0.id == server.id })

        case .editServer(let name, let options):
            var server = try server(name)
            try apply(options, to: &server)
            store.save(server)
            await waitForJobs([server])
            return statusText(only: store.servers.first { $0.id == server.id })

        case .removeServer(let name):
            let server = try server(name)
            store.remove(server)
            return "Removed \(server.title)"

        case .addShare(let name, let share):
            var server = try server(name)
            let share = share.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "/\\")))
            guard !share.isEmpty else { throw Failure("The share name is empty.") }
            if !Server.list(server.chosen, contains: share) { server.setChosen(true, share: share) }
            if !Server.list(server.known, contains: share) { server.known.append(share) }
            store.save(server)
            await waitForJobs([server])
            return statusText(only: store.servers.first { $0.id == server.id })

        case .removeShare(let name, let share):
            var server = try server(name)
            guard Server.list(server.chosen, contains: share) else { throw Failure("\(server.title) has no share \u{201C}\(share)\u{201D}.") }
            server.setChosen(false, share: share)
            store.update(server)
            return "Removed \(share) from \(server.title)"

        case .setShareAutomatic(let name, let shareName, let isOn):
            let server = try server(name)
            let share = try share(named: shareName, on: server)
            store.setAutomatic(isOn, share: share)
            return "\(share.name) connects automatically: \(isOn ? "on" : "off")"

        case .listUsers:
            if store.credentials.isEmpty { return "No users" }
            return store.credentials.map { credential in
                let servers = store.servers(using: credential).map(\.title)
                let password = store.hasPassword(credential) ? "" : " (no password)"
                return credential.user + password + (servers.isEmpty ? "" : " — " + servers.joined(separator: ", "))
            }.joined(separator: "\n")

        case .addUser(let name):
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw Failure("A user name is required.") }
            guard store.credential(named: name) == nil else { throw Failure("\(name) is already there. Use magicmount user password.") }
            guard let password, !password.isEmpty else { throw Failure("A password is required.") }
            guard store.save(Credential(user: name), password: password) else { throw Failure("The keychain didn't save the password.") }
            return "Added \(name)"

        case .setPassword(let name):
            guard let credential = store.credential(named: name) else { throw Failure("There's no user \u{201C}\(name)\u{201D}.") }
            guard let password, !password.isEmpty else { throw Failure("A password is required.") }
            guard store.save(credential, password: password) else { throw Failure("The keychain didn't save the password. The old one stays.") }
            return "Saved the password for \(credential.user)"

        case .removeUser(let name):
            guard let credential = store.credential(named: name) else { throw Failure("There's no user \u{201C}\(name)\u{201D}.") }
            store.remove(credential)
            return "Removed \(credential.user)"

        case .importFile(let path, let parts):
            let url = CLI.resolve(path, in: directory)
            guard let data = try? Data(contentsOf: url) else { throw Failure("Can't read \(path).") }
            let file: ConfigFile
            do {
                file = try ConfigFile.read(data)
            } catch {
                throw Failure(error.localizedDescription)
            }
            let result = ConfigTransfer.importFile(file, parts: parts, store: store, settings: settings)
            applyMenuBarIcon()
            var text = result.summary
            if !result.needUser.isEmpty { text += "\nSet one with: magicmount server edit <server> --user NAME" }
            if result.languageChanged { text += "\nRestart Magic Mount to use the new language." }
            return text

        case .export(let path, let parts):
            let file = ConfigTransfer.export(parts, store: store, settings: settings)
            let data = file.data()
            guard let path else { return String(decoding: data, as: UTF8.self) }
            var url = CLI.resolve(path, in: directory)
            if url.pathExtension.isEmpty { url.appendPathExtension(ConfigFile.fileExtension) }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                throw Failure("Can't write \(url.path): \(error.localizedDescription)")
            }
            return "Exported \(ConfigTransfer.describe(file)) to \(url.path)"

        case .setting(let setting, let isOn):
            switch setting {
            case .menuBarIcon:
                settings.showsMenuBarIcon = isOn
                applyMenuBarIcon()
            case .disconnectOnQuit:
                settings.disconnectsOnQuit = isOn
            case .disconnectWhenLost:
                settings.disconnectsWhenLost = isOn
            case .autoUpdate:
                guard Updater.shared.isAvailable else { throw Failure("Updates need the app from a release.") }
                Updater.shared.checksAutomatically = isOn
            case .startAtLogin:
                // Turning off what's already off isn't an error.
                guard LoginItem.isEnabled != isOn else { return "\(setting.rawValue): \(isOn ? "on" : "off") already" }
                do {
                    try LoginItem.set(isOn)
                } catch {
                    throw Failure("Can't change start-at-login: \(error.localizedDescription). Check System Settings > General > Login Items.")
                }
            }
            return "\(setting.rawValue): \(isOn ? "on" : "off")"

        case .listSettings:
            let values: [(Command.Setting, Bool)] = [(.menuBarIcon, settings.showsMenuBarIcon),
                                                     (.startAtLogin, LoginItem.isEnabled),
                                                     (.disconnectOnQuit, settings.disconnectsOnQuit),
                                                     (.disconnectWhenLost, settings.disconnectsWhenLost),
                                                     (.autoUpdate, Updater.shared.checksAutomatically)]
            return values.map { "\($0.0.rawValue): \($0.1 ? "on" : "off")" }.joined(separator: "\n")

        case .showSettings(let tab):
            switch tab {
            case .general: showSettings(.general)
            case .servers: showSettings(.servers)
            case .users: showSettings(.signIns)
            case .about: showSettings(.about)
            }
            return ""

        case .diagnostics:
            return store.diagnostics()

        case .log:
            return Log.fileURL.path

        case .finderSidebar(let name, let shareName):
            let share = try share(named: shareName, on: try server(name))
            guard case .connected(let mountPoint) = store.state(of: share) else {
                throw Failure("Connect \(share.name) first: magicmount connect \(name) \(share.name)")
            }
            SidebarHelp.show(mountPoint)
            return "Drag \u{201C}\(share.name)\u{201D} from the Finder window into Favorites in the sidebar."

        case .checkForUpdates:
            guard Updater.shared.isAvailable else { throw Failure("Updates need the app from a release.") }
            checkForUpdates()
            return ""

        case .quit:
            // A run loop timer, not the main queue: terminateLater waits in a nested run loop,
            // and from inside a main-queue block the queue (and so the disconnect) never runs again.
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0.3)
            return "Quitting Magic Mount"
        }
    }

    // MARK: Helpers

    private func server(_ name: String) throws -> Server {
        guard let server = store.server(named: name) else { throw Failure("There's no server \u{201C}\(name)\u{201D}.") }
        return server
    }

    private func share(named name: String, on server: Server) throws -> ServerShare {
        guard let share = store.shares(of: server).first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw Failure("\(server.title) has no share \u{201C}\(name)\u{201D}.")
        }
        return share
    }

    private func resolve(_ target: Command.Target) throws -> [Server] {
        switch target {
        case .all:
            if store.servers.isEmpty { throw Failure("There are no servers.") }
            return store.servers
        case .server(let name), .share(let name, _):
            return [try server(name)]
        }
    }

    private func apply(_ options: Command.ServerOptions, to server: inout Server) throws {
        switch options.signIn {
        case .macOS?:
            server.usesGuest = false
            server.credentialID = nil
        case .guest?:
            server.usesGuest = true
            server.credentialID = nil
        case .user(let name)?:
            guard let credential = store.credential(named: name) else {
                throw Failure("There's no user \u{201C}\(name)\u{201D}. Add it first: magicmount user add \(name)")
            }
            server.usesGuest = false
            server.credentialID = credential.id
        case nil:
            break
        }
        for share in options.shares where !Server.list(server.chosen, contains: share) {
            server.setChosen(true, share: share)
            if !Server.list(server.known, contains: share) { server.known.append(share) }
        }
        if let value = options.connectAutomatically {
            server.setAllAutomatic(value)
            if !value { server.autoShares = [] }
        }
        if let value = options.addsNewShares { server.usesAllShares = value }
    }

    /// Waits until the servers' jobs are done, at most a minute.
    private func waitForJobs(_ servers: [Server]) async {
        try? await Task.sleep(for: .milliseconds(200))
        let deadline = Date().addingTimeInterval(60)
        while servers.contains(where: store.isBusy), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private func report(_ target: Command.Target, _ servers: [Server]) throws -> String {
        let text = servers.map { server in statusText(only: store.servers.first { $0.id == server.id }) }.joined(separator: "\n")
        let failed = servers.contains { server in
            if case .share(_, let name) = target {
                return store.shares(of: server).contains { share in
                    guard share.name.caseInsensitiveCompare(name) == .orderedSame else { return false }
                    if case .failed = store.state(of: share) { return true }
                    return false
                }
            }
            return store.serverErrors[server.id] != nil
        }
        if failed { throw Failure(text) }
        return text
    }

    private func statusText(only: Server? = nil) -> String {
        let servers = only.map { [$0] } ?? store.servers
        if servers.isEmpty { return "No servers. Add one: magicmount server add <address>" }
        return servers.map { server in
            var lines: [String] = []
            let signIn = store.credential(for: server)?.user
                ?? (server.needsUser ? "no user" : (server.signsInAsGuest ? "guest" : "macOS"))
            var head = "\(server.title) (\(signIn))"
            if let error = store.serverErrors[server.id] {
                head += " — \(error.message)"
            } else if store.unreachable.contains(server.id) {
                head += " — not reachable on this network"
            }
            lines.append(head)
            let shares = store.shares(of: server)
            if shares.isEmpty { lines.append("  no shares") }
            for share in shares {
                let auto = server.connectsAutomatically(share.name) ? "  auto" : ""
                lines.append("  \(share.name): \(ShareStore.describe(store.state(of: share)))\(auto)")
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    private func statusJSON() -> String {
        struct ShareInfo: Encodable {
            let name: String
            let state: String
            let mountPoint: String?
            let error: String?
            let errorCode: String?
            let automatic: Bool
        }
        struct ServerInfo: Encodable {
            let address: String
            let signIn: String
            let user: String?
            let reachable: Bool
            let error: String?
            /// Stays the same in every language, for scripts.
            let errorCode: String?
            let connectAutomatically: Bool
            let addsNewShares: Bool
            let shares: [ShareInfo]
        }
        let info = store.servers.map { server in
            let credential = store.credential(for: server)
            return ServerInfo(
                address: server.address,
                signIn: credential != nil ? "user" : (server.signsInAsGuest ? "guest" : "macos"),
                user: credential?.user,
                reachable: !store.unreachable.contains(server.id),
                error: store.serverErrors[server.id]?.message,
                errorCode: store.serverErrors[server.id]?.code,
                connectAutomatically: server.connectsAllAutomatically,
                addsNewShares: server.usesAllShares,
                shares: store.shares(of: server).map { share in
                    let state = store.state(of: share)
                    var name = "disconnected", mount: String?, error: ConnectError?
                    switch state {
                    case .connected(let url): name = "connected"; mount = url.path
                    case .connecting: name = "connecting"
                    case .failed(let failure): name = "failed"; error = failure
                    case .noAccess: name = "noAccess"
                    case .disconnected: break
                    }
                    return ShareInfo(name: share.name, state: name, mountPoint: mount,
                                     error: error?.message, errorCode: error?.code,
                                     automatic: server.connectsAutomatically(share.name))
                })
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(info)) ?? Data(), as: UTF8.self)
    }
}

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
