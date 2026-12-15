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
    var jobTimeout: Duration = .seconds(90)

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
            return try await connectionReport(target, servers)

        case .disconnect(let target):
            store.refresh()
            let servers = try resolve(target)
            var shares: [ServerShare] = []
            if case .share(_, let name) = target {
                shares = [try share(named: name, on: servers[0])]
            } else {
                shares = servers.flatMap(store.shares(of:))
            }
            if target == .all {
                await store.disconnectAllNow()
            } else {
                if case .server = target {
                    for server in servers {
                        store.stopped.insert(server.id)
                        store.invalidate(server.id)
                        await store.jobs[server.id]?.value
                    }
                }
                for share in shares { _ = await store.disconnectNow(share) }
            }
            store.refresh()
            let refused = shares.filter { store.state(of: $0).isConnected }.map(\.name)
            guard refused.isEmpty else { throw Failure("Couldn't disconnect \(refused.joined(separator: ", ")). Is a file still open?") }
            return servers.map { statusText(only: $0) }.joined(separator: "\n")

        case .findShares(let name):
            let server = try server(name)
            let result = await store.findShares(on: server, credential: store.credential(for: server), password: nil)
            switch result {
            case .success(let names): return names.isEmpty ? "No shares" : names.joined(separator: "\n")
            case .failure(let error): throw Failure(error.message)
            }

        case .addServer(let address, let options):
            guard ServerAddress(address) != nil else { throw Failure("\u{201C}\(address)\u{201D} isn't a server address.") }

            var server = Server()
            server.address = address
            try apply(options, to: &server)
            guard !store.duplicate(server) else { throw Failure("This account already has a profile on this server.") }
            server.normalize()
            store.save(server)
            return try await connectionReport(.server(server.title), [server], prefix: "Added \(server.title)\n")

        case .editServer(let name, let options):
            var server = try server(name)
            try apply(options, to: &server)
            guard !store.duplicate(server) else { throw Failure("This account already has a profile on this server.") }
            store.save(server)
            return try await connectionReport(.server(server.title), [server])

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
            return try await connectionReport(.share(server: server.title, share: share), [server])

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

        case .listExternal:
            store.refresh()
            let mounts = store.externalMounts
            if mounts.isEmpty { return "No external SMB mounts" }
            return mounts.map { mount in
                let host = mount.host.contains(":") ? "[\(mount.host)]" : mount.host
                let port = mount.port.map { ":\($0)" } ?? ""
                return "\(mount.mountPoint.path)\t\(host)\(port)/\(mount.share)\t\(mount.user ?? "-")"
            }.joined(separator: "\n")

        case .adopt(let path, let name):
            store.refresh()
            let point = CLI.resolve(path, in: directory).path
            guard let mount = store.externalMounts.first(where: { $0.mountPoint.path == point }) else {
                throw Failure("No external SMB mount at \(point). Run magicmount external list.")
            }
            let user = try name.map { try credential($0) }
            guard store.adopt(mount, credential: user) else { throw Failure("Couldn't adopt \(point).") }
            return "Adopted \(point)"

        case .ticket(let name, let request):
            let user = try credential(name)
            guard user.isActiveDirectory else { throw Failure("\(name) isn't an Active Directory user.") }
            if request {
                guard store.hasPassword(user) else { throw Failure("Set a password for \(name) first.") }
                // A background cache read can queue a manual request without setting busy.
                // Supersede that read, but join an actual sign-in already in progress.
                if store.tickets.states[user.id]?.busy != true {
                    store.tickets.forget(user.id)
                    store.tickets.check(user, store: store, manual: true)
                }
                return try await ticketResult(user)
            }
            let system = store.ticketSystem
            let ticket = await Blocking.run { Kerberos.ticket(for: user, in: system.tickets()) }
            let text = ticketText(user, ticket: ticket)
            guard ticket != nil else { throw Failure(text) }
            return text

        case .listUsers:
            if store.credentials.isEmpty { return "No users" }
            return store.credentials.map { credential in
                let servers = store.servers(using: credential).map(\.title)
                let password = store.hasPassword(credential) ? "" : " (no password)"
                let description = credential.isActiveDirectory
                    ? ticketText(credential, ticket: store.tickets.states[credential.id]?.ticket) : credential.user
                return description + password + (servers.isEmpty ? "" : " — " + servers.joined(separator: ", "))
            }.joined(separator: "\n")

        case .addUser(let name, let options):
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw Failure("A user name is required.") }
            guard store.credential(named: name) == nil else { throw Failure("\(name) is already there. Use magicmount user password.") }
            guard let password, !password.isEmpty else { throw Failure("A password is required.") }
            let user = try configured(Credential(user: name), options: options, password: password)
            guard store.save(user, password: password) else { throw Failure("The keychain didn't save the password.") }
            return try await saved("Added \(name)", user: user)

        case .editUser(let name, let options):
            let original = try credential(name)
            let replacement = options.newName == nil ? "" : (password ?? "")
            guard options.newName == nil || !replacement.isEmpty else {
                throw Failure("Renaming a user requires a fresh password.")
            }
            let user = try configured(original, options: options, password: replacement)
            guard store.save(user, password: replacement) else { throw Failure("Couldn't save the user.") }
            if user.isActiveDirectory && (!replacement.isEmpty || (original != user && user.renewsTicket)) {
                return try await saved("Updated \(user.user)", user: user)
            }
            return "Updated \(user.user)"

        case .setPassword(let name):
            guard let credential = store.credential(named: name) else { throw Failure("There's no user \u{201C}\(name)\u{201D}.") }
            guard let password, !password.isEmpty else { throw Failure("A password is required.") }
            guard store.save(credential, password: password) else { throw Failure("The keychain didn't save the password. The old one stays.") }
            return try await saved("Saved the password for \(credential.user)", user: credential)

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

    private func wait(for operation: String, while pending: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: jobTimeout)
        while pending() {
            guard ContinuousClock.now < deadline else { throw Failure("Timed out waiting for \(operation).") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func ticketText(_ user: Credential, ticket: KerberosTicket?) -> String {
        let state = store.tickets.states[user.id]
        let dc = user.domainController.isEmpty ? "auto" : user.domainController
        let target = user.useDomain && !user.domainController.isEmpty ? "domain" : "DC"
        var text = "\(user.user) (AD, \(target): \(dc), auto-renew: \(user.renewsTicket ? "on" : "off"))"
        if let ticket, ticket.expires > .now {
            if ticket.principal.caseInsensitiveCompare(user.trimmedUser) != .orderedSame {
                text += " signed in as \(ticket.principal)"
            }
            text += " ticket expires \(ticket.expires.ISO8601Format())"
        } else {
            text += " no valid ticket"
        }
        if state?.busy == true { text += " (requesting)" }
        if let failure = state?.failure { text += " - \(failure.message)" }
        else if store.tickets.isBlocked(user.id) { text += " - password rejected" }
        return text
    }

    private func ticketResult(_ user: Credential) async throws -> String {
        // The successful request itself can change the local ticket binding.
        func currentUser() -> Credential? {
            store.credentials.first { current in
                var original = user
                original.binding = current.binding
                return original == current
            }
        }
        try await wait(for: "a ticket for \(user.user)") {
            currentUser() != nil && store.tickets.states[user.id]?.busy != false
        }
        guard let current = currentUser() else { throw Failure("The user changed during the request.") }
        let state = store.tickets.states[user.id]
        let text = ticketText(current, ticket: state?.ticket)
        guard state?.failure == nil, (state?.ticket?.expires ?? .distantPast) > .now else { throw Failure(text) }
        return text
    }

    private func saved(_ message: String, user: Credential) async throws -> String {
        guard user.isActiveDirectory else { return message }
        do {
            return message + "\n" + (try await ticketResult(user))
        } catch let failure as Failure {
            throw Failure(message + "\n" + failure.message)
        }
    }

    private func credential(_ name: String) throws -> Credential {
        guard let user = store.credential(named: name) else { throw Failure("There's no user named \(name).") }
        return user
    }

    private func configured(_ original: Credential, options: Command.UserOptions, password: String) throws -> Credential {
        var user = original
        if let name = options.newName {
            user.user = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let other = store.credential(named: user.user), other.id != user.id {
                throw Failure("\(user.user) is already there.")
            }
        }
        if let ad = options.activeDirectory { user.isActiveDirectory = ad }
        if user.isActiveDirectory {
            if let controller = options.controller {
                user.domainController = controller
                user.useDomain = options.useDomain
            }
            if let renew = options.renew { user.renewsTicket = renew }
        } else {
            guard options.controller == nil, options.renew == nil else {
                throw Failure("--domain, --dc and --auto-renew require an Active Directory user.")
            }
            user.domainController = ""
            user.useDomain = false
            user.renewsTicket = true
        }
        guard user.isComplete(password: password, hasSavedPassword: password.isEmpty && store.hasPassword(user)) else {
            throw Failure("Check the user name, domain controller and saved password. Active Directory requires name@domain.example.")
        }
        return user
    }

    private func server(_ name: String) throws -> Server {
        if !name.contains("#"), store.profiles(at: name).count > 1 {
            throw Failure("Multiple profiles. Use server#user or server#UUID from status.")
        }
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

    private func connectionReport(_ target: Command.Target, _ servers: [Server], prefix: String = "") async throws -> String {
        try await wait(for: "shares to connect") { servers.contains(where: store.isBusy) }
        store.refresh()
        var lines: [String] = []
        var failed = false
        for original in servers {
            guard let server = store.servers.first(where: { $0.id == original.id }) else {
                throw Failure("\(original.title) was removed during the connection.")
            }
            lines.append(statusText(only: server))
            let shares: [ServerShare]
            if case .share(_, let name) = target {
                shares = [try share(named: name, on: server)]
            } else {
                shares = store.shares(of: server)
                if store.serverErrors[server.id] != nil { failed = true }
            }
            if shares.isEmpty || shares.contains(where: { !store.state(of: $0).isConnected }) {
                failed = true
            }
        }
        let text = prefix + lines.joined(separator: "\n")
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
            if store.profiles(at: server.address).count > 1 { head += "  \(server.title)#\(server.id)" }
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
                    case .noAccess: name = "noAccess"; error = .noAccess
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
