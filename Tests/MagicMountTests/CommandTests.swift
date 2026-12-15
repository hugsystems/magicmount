import XCTest
@testable import MagicMount

final class CommandTests: XCTestCase {
    func testConnectTargets() throws {
        XCTAssertEqual(try Command.parse(["connect"]), .connect(.all))
        XCTAssertEqual(try Command.parse(["disconnect", "--all"]), .disconnect(.all))
        XCTAssertEqual(try Command.parse(["connect", "nas"]), .connect(.server("nas")))
        XCTAssertEqual(try Command.parse(["connect", "nas", "Projekte"]),
                       .connect(.share(server: "nas", share: "Projekte")))
    }

    func testServerAddOptions() throws {
        let command = try Command.parse(["server", "add", "nas", "--user", "AD\\anna", "--share", "A", "--share", "B", "--auto", "off"])
        var options = Command.ServerOptions()
        options.signIn = .user("AD\\anna")
        options.shares = ["A", "B"]
        options.connectAutomatically = false
        XCTAssertEqual(command, .addServer(address: "nas", options: options))
    }

    func testServerSignInMustBeUnambiguous() {
        for options in [["--guest", "--user", "anna"], ["--user", "--macos"], ["--user", "a", "--user", "b"]] {
            XCTAssertThrowsError(try Command.parse(["server", "add", "nas"] + options))
        }
        XCTAssertThrowsError(try Command.parse(["server", "add", "smb://anna:secret@nas/docs"]))
    }

    func testDomainAndControllerAreExclusive() throws {
        let name = "alex@example.com"
        let add = try Command.parse(["user", "add", name, "--ad", "--domain", "ad.example.com"])
        XCTAssertEqual(add, .addUser(name, .init(activeDirectory: true, controller: "ad.example.com", useDomain: true)))
        XCTAssertThrowsError(try Command.parse(["user", "edit", name, "--domain", "ad.example.com", "--dc", "dc01"]))
        XCTAssertThrowsError(try Command.parse(["user", "add", name, "--domain", "ad.example.com"]))
    }

    func testDirectoryOptions() throws {
        let name = "anna@ad.example.com"
        let add = try Command.parse(["user", "add", name, "--ad", "--dc", "dc.example.com", "--auto-renew", "off"])
        XCTAssertEqual(add, .addUser(name, .init(activeDirectory: true, controller: "dc.example.com", renew: false)))
        XCTAssertTrue(add.needsPassword)
        let edit = try Command.parse(["user", "edit", name, "--dc", "auto", "--auto-renew", "on"])
        XCTAssertEqual(edit, .editUser(name, .init(controller: "", renew: true)))
        XCTAssertFalse(edit.needsPassword)
        XCTAssertThrowsError(try Command.parse(["user", "add", name, "--dc", "dc.example.com"]))
        XCTAssertThrowsError(try Command.parse(["user", "edit", name, "--dc", "--ad"]))
        XCTAssertThrowsError(try Command.parse(["user", "add", name, "--ad", "--password", "secret"]))
        XCTAssertThrowsError(try Command.parse(["user", "edit", name]))
    }

    func testTicketCommands() throws {
        XCTAssertEqual(try Command.parse(["ticket", "status", "anna"]), .ticket("anna", request: false))
        XCTAssertEqual(try Command.parse(["ticket", "request", "anna"]), .ticket("anna", request: true))
        XCTAssertThrowsError(try Command.parse(["ticket", "request", "anna", "secret"]))
    }

    @MainActor
    func testInvalidDirectoryInputAndTicketErrors() async {
        let defaults = scratchDefaults()
        let system = FakeSystem()
        let store = ShareStore(defaults: defaults, system: system)
        let runner = CommandRunner(store: store, settings: AppSettings(defaults: defaults),
                                   showSettings: { _ in }, applyMenuBarIcon: {})
        for args in [["user", "add", "anna", "--ad"],
                     ["user", "add", "anna@ad.example.com", "--ad", "--dc", "bad/host"]] {
            let result = await runner.run(.init(arguments: args, password: "example"))
            XCTAssertEqual(result.status, CLI.Exit.failed)
        }
        XCTAssertTrue(system.passwords.value.isEmpty)
        let user = Credential(user: "anna")
        XCTAssertTrue(store.save(user, password: "example"))
        for args in [["ticket", "request", "anna"], ["ticket", "status", "missing"],
                     ["user", "edit", "anna", "--auto-renew", "off"]] {
            let result = await runner.run(.init(arguments: args))
            XCTAssertEqual(result.status, CLI.Exit.failed)
        }
        XCTAssertEqual(store.credentials, [user])
    }

    @MainActor
    func testRenameRequiresFreshPassword() async throws {
        let defaults = scratchDefaults()
        let system = FakeSystem()
        let store = ShareStore(defaults: defaults, system: system)
        let runner = CommandRunner(store: store, settings: AppSettings(defaults: defaults),
                                   showSettings: { _ in }, applyMenuBarIcon: {})
        let original = Credential(user: "anna")
        XCTAssertTrue(store.save(original, password: "old"))
        let args = ["user", "edit", "anna", "--name", "alex"]
        XCTAssertTrue(try Command.parse(args).needsPassword)
        let missing = await runner.run(.init(arguments: args))
        XCTAssertEqual(missing.status, CLI.Exit.failed)
        XCTAssertEqual(store.credentials, [original])
        let updated = await runner.run(.init(arguments: args, password: "replacement"))
        XCTAssertEqual(updated.status, CLI.Exit.ok)
        XCTAssertEqual(store.credential(named: "alex")?.id, original.id)
        XCTAssertEqual(system.passwords.value[original.id], "replacement")
        XCTAssertFalse(updated.output.contains("replacement"))
    }

    func testPasswordNeverInArguments() throws {
        XCTAssertTrue(try Command.parse(["user", "add", "anna"]).needsPassword)
        XCTAssertThrowsError(try Command.parse(["user", "add", "anna", "secret"]))
    }

    func testStatusJSONAndErrors() throws {
        XCTAssertEqual(try Command.parse(["status", "--json"]), .status(json: true))
        XCTAssertThrowsError(try Command.parse(["frobnicate"]))
        XCTAssertThrowsError(try Command.parse(["set", "menu-bar-icon", "maybe"]))
        XCTAssertEqual(try Command.parse(["set", "menu-bar-icon", "off"]), .setting(.menuBarIcon, false))
        XCTAssertEqual(try Command.parse(["set", "auto-update", "on"]), .setting(.autoUpdate, true))
        XCTAssertEqual(try Command.parse(["update"]), .checkForUpdates)
        XCTAssertThrowsError(try Command.parse(["set", "disconnect-when-lost", "off"]))
        XCTAssertEqual(try Command.parse(["set"]), .listSettings)
        XCTAssertEqual(try Command.parse(["settings"]), .showSettings(.general))
        XCTAssertEqual(try Command.parse(["settings", "Users"]), .showSettings(.users))
        XCTAssertThrowsError(try Command.parse(["settings", "nope"]))
        XCTAssertEqual(try Command.parse(["Server", "Remove", "nas"]), .removeServer("nas"))
        XCTAssertEqual(try Command.parse(["share", "ADD", "nas", "A"]), .addShare(server: "nas", share: "A"))
        XCTAssertThrowsError(try Command.parse(["user", "dlete", "x"])) { error in
            XCTAssertTrue("\(error)".hasPrefix("Unknown user command"))
        }
        XCTAssertEqual(try Command.parse(["share", "auto", "s", "x", "on"]), .setShareAutomatic(server: "s", share: "x", isOn: true))
    }

    func testOnlyCommandWordsAreCommands() {
        XCTAssertTrue(CLI.isCommand(["status"]))
        XCTAssertFalse(CLI.isCommand([]))
        // Launch Services and Xcode pass arguments like these to apps.
        XCTAssertFalse(CLI.isCommand(["-NSDocumentRevisionsDebugMode", "YES"]))
        XCTAssertFalse(CLI.isCommand(["-psn_0_12345"]))
        XCTAssertFalse(CLI.isCommand(["-AppleLanguages", "(de)"]))
        XCTAssertTrue(CLI.isCommand(["stauts"]), "a typo fails instead of starting the app")
        XCTAssertTrue(CLI.isCommand(["--jsno"]))
        XCTAssertTrue(CLI.isCommand(["Status"]))
        XCTAssertEqual(try Command.parse(["Status"]), .status(json: false))
        XCTAssertThrowsError(try Command.parse(["stauts"])) { error in
            XCTAssertTrue("\(error)".hasPrefix("Unknown command"))
        }
    }
}

final class CLITests: XCTestCase {
    @MainActor
    func testProfileCLI() async throws {
        let defaults = scratchDefaults()
        let store = ShareStore(defaults: defaults, system: FakeSystem())
        let runner = CommandRunner(store: store, settings: AppSettings(defaults: defaults),
                                   showSettings: { _ in }, applyMenuBarIcon: {})
        for name in ["a", "b"] {
            XCTAssertTrue(store.save(Credential(user: name), password: "fixture"))
            let add = await runner.run(.init(arguments: ["server", "add", "nas", "--user", name, "--share", "Media"]))
            XCTAssertEqual(add.status, CLI.Exit.ok, add.output)
        }
        for args in [["server", "remove", "nas"], ["server", "add", "nas:445", "--user", "a"],
                     ["server", "edit", "nas#b", "--user", "a"]] {
            let result = await runner.run(.init(arguments: args))
            XCTAssertNotEqual(result.status, CLI.Exit.ok)
        }
        let stop = await runner.run(.init(arguments: ["disconnect", "nas#b"]))
        XCTAssertEqual(stop.status, CLI.Exit.ok)
        XCTAssertEqual(store.managed.values.map(\.user), ["a"])
    }

    @MainActor
    func testConnectionResultsAndDefaultSignIn() async throws {
        let defaults = scratchDefaults()
        let system = FakeSystem()
        let store = ShareStore(defaults: defaults, system: system)
        let runner = CommandRunner(store: store, settings: AppSettings(defaults: defaults),
                                   showSettings: { _ in }, applyMenuBarIcon: {})
        XCTAssertTrue(store.save(Credential(user: "unused"), password: "example"))
        system.mountCodes.value = ["Denied": EACCES, "Cancelled": ECANCELED]
        let add = await runner.run(.init(arguments: ["server", "add", "nas", "--share", "OK", "--share", "Denied"]))
        XCTAssertEqual(add.status, CLI.Exit.failed)
        let server = try XCTUnwrap(store.server(named: "nas"))
        XCTAssertNil(server.credentialID)
        for args in [["connect", "nas"], ["connect", "--all"], ["connect", "nas", "Denied"],
                     ["share", "add", "nas", "Cancelled"], ["connect", "nas", "Cancelled"]] {
            let result = await runner.run(.init(arguments: args))
            XCTAssertEqual(result.status, CLI.Exit.failed, result.output)
        }
        let ok = await runner.run(.init(arguments: ["connect", "nas", "OK"]))
        XCTAssertEqual(ok.status, CLI.Exit.ok, ok.output)
        let status = await runner.run(.init(arguments: ["status", "--json"]))
        XCTAssertTrue(status.output.contains(#""errorCode" : "noAccess""#))
    }

    @MainActor
    func testTimeoutAndEmptyServerFail() async {
        let defaults = scratchDefaults()
        let system = FakeSystem()
        let store = ShareStore(defaults: defaults, system: system)
        var runner = CommandRunner(store: store, settings: AppSettings(defaults: defaults),
                                   showSettings: { _ in }, applyMenuBarIcon: {})
        store.update(Server(address: "empty"))
        let empty = await runner.run(.init(arguments: ["connect", "empty"]))
        XCTAssertEqual(empty.status, CLI.Exit.failed)
        runner.jobTimeout = .zero
        let timeout = await runner.run(.init(arguments: ["connect", "empty"]))
        XCTAssertEqual(timeout.status, CLI.Exit.failed)
        XCTAssertTrue(timeout.output.contains("Timed out"))
        XCTAssertLessThan(CLI.handlerTimeout, CLI.timeout)
    }

    @MainActor
    func testExternalMountSelection() async throws {
        let defaults = scratchDefaults()
        let system = FakeSystem()
        let store = ShareStore(defaults: defaults, system: system)
        let runner = CommandRunner(store: store, settings: AppSettings(defaults: defaults),
                                   showSettings: { _ in }, applyMenuBarIcon: {})
        XCTAssertTrue(store.save(Credential(user: "unused"), password: "example"))
        let path = "/Volumes/Team Data"
        system.mounted.value = [try XCTUnwrap(Volumes.parse(from: "//anna@nas:8445/Team%20Data", on: path))]
        let list = await runner.run(.init(arguments: ["external", "list"]))
        XCTAssertEqual(list.status, CLI.Exit.ok)
        XCTAssertTrue(list.output.contains("nas:8445"))
        XCTAssertTrue(list.output.contains("anna"))
        XCTAssertTrue(list.output.contains(path))
        let missing = await runner.run(.init(arguments: ["external", "adopt", path, "--user", "missing"]))
        XCTAssertEqual(missing.status, CLI.Exit.failed)
        XCTAssertTrue(store.servers.isEmpty)
        let added = await runner.run(.init(arguments: ["external", "adopt", path]))
        XCTAssertEqual(added.status, CLI.Exit.ok, added.output)
        XCTAssertNil(try XCTUnwrap(store.server(named: "nas:8445")).credentialID)
        let again = await runner.run(.init(arguments: ["external", "adopt", path]))
        XCTAssertEqual(again.status, CLI.Exit.failed)
        XCTAssertThrowsError(try Command.parse(["external", "adopt", path, "--password", "secret"]))
    }

    func testRelativePathsStartWhereTyped() {
        XCTAssertEqual(CLI.resolve("a.magicmount", in: "/Users/x/Desktop").path, "/Users/x/Desktop/a.magicmount")
        XCTAssertEqual(CLI.resolve("../b", in: "/Users/x/Desktop").path, "/Users/x/b")
        XCTAssertEqual(CLI.resolve("/tmp/c", in: "/Users/x").path, "/tmp/c")
        XCTAssertEqual(CLI.resolve("~/d", in: "/tmp").path, NSHomeDirectory() + "/d")
        XCTAssertEqual(CLI.resolve("e", in: nil).lastPathComponent, "e")
    }

    @MainActor
    func testUsageErrorsExitWithTwo() async {
        let defaults = scratchDefaults()
        let runner = CommandRunner(store: ShareStore(defaults: defaults, system: FakeSystem()),
                                   settings: AppSettings(defaults: defaults), showSettings: { _ in }, applyMenuBarIcon: {})
        let typo = await runner.run(CLI.Request(arguments: ["stauts"]))
        XCTAssertEqual(typo.status, CLI.Exit.usage)
        let missing = await runner.run(CLI.Request(arguments: ["connect", "nothere.invalid"]))
        XCTAssertEqual(missing.status, CLI.Exit.failed)
    }
}

final class ConfigFileTests: XCTestCase {
    func testRoundTrip() throws {
        var entry = ConfigFile.Entry(address: "nas.example")
        entry.signIn = .user
        entry.user = "anna"
        entry.shares = ["Projekte", "geheim$"]
        entry.connectAutomatically = false
        entry.automaticShares = ["Projekte"]
        let file = ConfigFile(servers: [entry])
        XCTAssertEqual(try ConfigFile.read(file.data()), file)
    }

    func testNoPasswordField() throws {
        var entry = ConfigFile.Entry(address: "s")
        entry.user = "anna"
        let text = String(decoding: ConfigFile(servers: [entry]).data(), as: UTF8.self)
        XCTAssertFalse(text.lowercased().contains("password"))
    }

    func testMinimalFileAndRejects() throws {
        let file = try ConfigFile.read(Data(#"{"servers":[{"address":"nas","user":"x"}]}"#.utf8))
        XCTAssertEqual(file.servers?.first?.signIn, .user)
        XCTAssertEqual(file.servers?.first?.connectAutomatically, true)
        XCTAssertNil(file.settings, "old files have no settings")
        XCTAssertThrowsError(try ConfigFile.read(Data("hello".utf8)))
        XCTAssertThrowsError(try ConfigFile.read(Data(#"{"format":"magicmount","version":9}"#.utf8)))
    }
}

final class ConfigPartsTests: XCTestCase {
    func testSettingsRoundTrip() throws {
        let both = ConfigFile(servers: [ConfigFile.Entry(address: "nas")],
                              settings: .init(startAtLogin: true, disconnectOnQuit: false,
                                              showMenuBarIcon: true, language: "de"))
        XCTAssertEqual(try ConfigFile.read(both.data()), both)
        let onlySettings = ConfigFile(settings: .init(language: "en"))
        let read = try ConfigFile.read(onlySettings.data())
        XCTAssertNil(read.servers)
        XCTAssertEqual(read.settings?.language, "en")
        XCTAssertNil(read.settings?.showMenuBarIcon)
        let text = String(decoding: onlySettings.data(), as: UTF8.self)
        XCTAssertFalse(text.contains("servers"), "missing parts stay out of the file")
    }

    func testOnlyServersHasNoSettings() throws {
        let file = try ConfigFile.read(ConfigFile(servers: []).data())
        XCTAssertEqual(file.servers, [])
        XCTAssertNil(file.settings)
    }

    func testFlags() throws {
        XCTAssertEqual(ConfigParts(flags: []), .all)
        XCTAssertEqual(ConfigParts(flags: ["--servers"]), [.servers, .users])
        XCTAssertEqual(ConfigParts(flags: ["--servers", "--no-users"]), .servers)
        XCTAssertEqual(ConfigParts(flags: ["--no-users"]), [.servers, .settings])
        XCTAssertEqual(ConfigParts(flags: ["--settings", "x"]), .settings)
        XCTAssertEqual(ConfigParts(flags: ["--servers", "--settings"]), .all)
        XCTAssertEqual(try Command.parse(["export", "--settings", "a.magicmount"]), .export(path: "a.magicmount", parts: .settings))
        XCTAssertEqual(try Command.parse(["export"]), .export(path: nil, parts: .all))
        XCTAssertEqual(try Command.parse(["export", "--no-users", "t"]), .export(path: "t", parts: [.servers, .settings]))
        XCTAssertEqual(try Command.parse(["import", "--servers", "a"]), .importFile("a", parts: [.servers, .users]))
        XCTAssertEqual(try Command.parse(["import", "a"]), .importFile("a", parts: [.servers, .users]))
        XCTAssertEqual(try Command.parse(["import", "--settings", "a"]), .importFile("a", parts: .settings))
        XCTAssertThrowsError(try Command.parse(["import", "--servers"]))
    }

    @MainActor
    func testApplyChangesOnlyWhatIsSet() {
        let defaults = scratchDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.showsMenuBarIcon = true
        settings.disconnectsOnQuit = true
        XCTAssertFalse(settings.apply(.init(showMenuBarIcon: false)))
        XCTAssertFalse(settings.showsMenuBarIcon)
        XCTAssertTrue(settings.disconnectsOnQuit, "not in the file, not changed")
        XCTAssertFalse(settings.apply(.init(language: "xx")), "unknown languages are ignored")
        let before = settings.language
        let changes = settings.apply(.init(language: before == .de ? "en" : "de"))
        XCTAssertTrue(changes)
        XCTAssertFalse(settings.apply(.init(language: settings.language.rawValue)), "same language, no restart")
    }

    func testServerWithoutUserAsksForOne() throws {
        let file = try ConfigFile.read(Data(#"{"servers":[{"address":"nas","signIn":"user"},{"address":"pc1","signIn":"user","user":"anna"},{"address":"x"},{"address":"g","signIn":"guest"}]}"#.utf8))
        XCTAssertEqual(file.servers?.map(\.asksForUser), [true, false, false, false], "only a user without a name asks; macOS is a choice")
        var entry = ConfigFile.Entry(address: "nas")
        entry.signIn = .user
        let text = String(decoding: ConfigFile(servers: [entry]).data(), as: UTF8.self)
        XCTAssertTrue(text.contains("\"user\" :") == false && text.contains("\"signIn\" : \"user\""), text)
        XCTAssertTrue(try ConfigFile.read(Data(text.utf8)).servers?.first?.asksForUser == true, "round trip keeps it")
    }

    func testKeepingChosenShares() {
        var nas = ConfigFile.Entry(address: "nas")
        nas.shares = ["A", "B", "C"]
        nas.automaticShares = ["A", "C"]
        var pc1 = ConfigFile.Entry(address: "pc1")
        pc1.shares = ["D"]
        let file = ConfigFile(servers: [nas, pc1], settings: .init(language: "de"))
        let kept = file.keeping(servers: ["nas": ["A", "B"]])
        XCTAssertEqual(kept.servers?.map(\.address), ["nas"], "unchosen servers are left out")
        XCTAssertEqual(kept.servers?.first?.shares, ["A", "B"])
        XCTAssertEqual(kept.servers?.first?.automaticShares, ["A"])
        XCTAssertEqual(kept.servers?.first?.addsNewShares, false, "a trimmed server takes no new shares by itself")
        XCTAssertEqual(kept.settings, file.settings)
        XCTAssertEqual(file.keeping(servers: ["pc1": ["D"]]).servers?.first?.addsNewShares, true, "all shares kept")
        XCTAssertNil(ConfigFile(settings: .init()).keeping(servers: [:]).servers)
    }

    func testSummary() {
        var result = ImportResult()
        XCTAssertEqual(result.summary, String(localized: "Nothing was imported."))
        result.settingsApplied = true
        XCTAssertEqual(result.summary, String(localized: "Settings applied."))
        result.needUser = ["nas"]
        XCTAssertTrue(result.summary.contains("nas"))
    }
}

/// Imports into a store with its own defaults and a made-up system, so nothing touches the keychain or the network.
@MainActor
final class ImportTests: XCTestCase {
    private func makeStore() -> ShareStore {
        let system = FakeSystem()
        system.answer.value = .unreachable
        return ShareStore(defaults: scratchDefaults(), system: system)
    }

    private func entry(_ address: String, _ signIn: ConfigFile.Entry.SignIn, user: String? = nil,
                       shares: [String] = ["A"]) -> ConfigFile.Entry {
        var entry = ConfigFile.Entry(address: address)
        entry.signIn = signIn
        entry.user = user
        entry.shares = shares
        return entry
    }

    func testMacOSDoesNotAskAndLaterIsRemembered() {
        let store = makeStore()
        let result = store.importServers([entry("mac.invalid", .macOS), entry("ask.invalid", .user)])
        XCTAssertEqual(result.needUser, ["ask.invalid"])
        XCTAssertEqual(store.servers.map(\.needsUser), [false, true])
        let reloaded = try! JSONDecoder().decode(Server.self, from: JSONEncoder().encode(store.servers[1]))
        XCTAssertTrue(reloaded.needsUser, "Later survives a restart")
        XCTAssertEqual(store.importServers([entry("ask.invalid", .user)]).needUser, ["ask.invalid"], "asks again, still no user")
        XCTAssertEqual(store.servers.count, 2)
    }

    func testNewUserFromFileComesWithoutPassword() {
        let store = makeStore()
        let result = store.importServers([entry("a.invalid", .user, user: "anna")])
        XCTAssertEqual(result.needPassword, ["anna"])
        XCTAssertTrue(result.needUser.isEmpty)
        XCTAssertEqual(store.credential(for: store.servers[0])?.user, "anna")
        XCTAssertFalse(store.servers[0].needsUser)
    }

    func testPortsAreServersOfTheirOwn() {
        let store = makeStore()
        let result = store.importServers([entry("nas.invalid", .guest), entry("nas.invalid:8445", .guest),
                                          entry("NAS.invalid:445", .guest), entry("bad.invalid:-1", .guest),
                                          entry("bad.invalid:70000", .guest)])
        XCTAssertEqual(result.added, ["nas.invalid", "nas.invalid:8445"])
        XCTAssertEqual(result.updated, ["nas.invalid"], ":445 is the usual port")
        XCTAssertEqual(result.skipped, ["bad.invalid:-1", "bad.invalid:70000"])
        XCTAssertEqual(store.server(named: "nas.invalid:8445")?.address, "nas.invalid:8445")
        XCTAssertEqual(store.server(named: "nas.invalid")?.id, store.servers[0].id)
        XCTAssertEqual(store.servers.count, 2)
    }

    func testImportAgainOnlyChangesItsShares() {
        let store = makeStore()
        var first = entry("pc.invalid", .guest, shares: ["A", "B", "C"])
        first.addsNewShares = true
        store.importServers([first])
        var server = store.servers[0]
        server.setAutomatic(false, share: "B")
        store.updateShares(server)

        var again = entry("pc.invalid", .guest, shares: ["A", "D"])
        again.addsNewShares = false
        store.importServers([again])
        server = store.servers[0]
        XCTAssertTrue(server.usesAllShares, "a partial file keeps Use All")
        XCTAssertFalse(server.connectsAutomatically("B"), "B wasn't in the file and stays manual")
        XCTAssertTrue(server.connectsAutomatically("A"))
        XCTAssertTrue(server.connectsAutomatically("D"))
        XCTAssertEqual(Set(server.chosen), ["A", "B", "C", "D"])

        var all = entry("pc.invalid", .guest, shares: ["A", "B", "C", "D"])
        all.addsNewShares = false
        store.importServers([all])
        XCTAssertFalse(store.servers[0].usesAllShares, "a file with every share sets the server")
        XCTAssertTrue(store.servers[0].connectsAutomatically("B"))
    }

    func testSavedProfilesNeedSeparateConsent() throws {
        let store = makeStore()
        for name in ["anna", "bob"] {
            XCTAssertTrue(store.save(Credential(user: name), password: "fixture"))
        }
        let entries = [entry("nas.invalid", .user, user: "anna"), entry("nas.invalid", .user, user: "bob")]
        let result = store.importServers(entries)
        XCTAssertEqual(result.promptIDs.count, 2)
        XCTAssertTrue(store.servers.allSatisfy(\.needsUser))
        let anna = try XCTUnwrap(result.promptIDs[result.needUser[0]])
        let bob = try XCTUnwrap(result.promptIDs[result.needUser[1]])
        XCTAssertTrue(store.signIn("anna", password: "", servers: [anna]))
        XCTAssertFalse(store.signIn("anna", password: "", servers: [bob]))
        XCTAssertTrue(store.servers[1].needsUser)
        XCTAssertTrue(store.signIn("bob", password: "", servers: [bob]))
        XCTAssertEqual(store.server(named: "nas.invalid#anna")?.id, anna)
        XCTAssertEqual(store.server(named: "nas.invalid#bob")?.id, bob)
        let file = ConfigFile(servers: store.exportServers())
        XCTAssertEqual(try ConfigFile.read(file.data()).version, 3)
        XCTAssertEqual(file.keepingProfiles(["1": ["A"]]).servers?.compactMap(\.user), ["bob"])
    }

    func testProfileImport() {
        let store = makeStore()
        let entries = [entry("nas.invalid", .user, user: "anna"), entry("nas.invalid", .user, user: "bob")]
        store.importServers(entries)
        store.importServers(entries.reversed())
        XCTAssertEqual(store.servers.count, 2)
        XCTAssertEqual(Set(store.exportServers().compactMap(\.user)), ["anna", "bob"])
    }

    func testMostUsedUser() {
        let store = makeStore()
        XCTAssertNil(store.mostUsedCredential)
        store.importServers([entry("1.invalid", .user, user: "admin"), entry("2.invalid", .user, user: "anna"),
                             entry("3.invalid", .user, user: "anna")])
        XCTAssertEqual(store.mostUsedCredential?.user, "anna")
    }
}

final class ListSortTests: XCTestCase {
    func testClicksCycle() {
        var sort: ListSort? = nil
        sort = ListSort.next(after: sort, clicking: .name)
        XCTAssertEqual(sort, ListSort(column: .name))
        sort = ListSort.next(after: sort, clicking: .name)
        XCTAssertEqual(sort, ListSort(column: .name, ascending: false))
        sort = ListSort.next(after: sort, clicking: .name)
        XCTAssertNil(sort, "third click: back to the order added")
        sort = ListSort.next(after: ListSort(column: .name, ascending: false), clicking: .use)
        XCTAssertEqual(sort, ListSort(column: .use), "another column starts up again")
        XCTAssertEqual(ListSort(text: "-auto"), ListSort(column: .auto, ascending: false))
        XCTAssertEqual(ListSort(text: ListSort(column: .use).text), ListSort(column: .use))
        XCTAssertNil(ListSort(text: "x"))
        XCTAssertNil(ListSort(text: nil))
    }

    func testSortsServersAndShares() {
        let pc10 = Server(address: "pc10", chosen: ["A"], known: ["A"])
        let pc2 = Server(address: "PC2", chosen: ["B", "a", "C"], known: ["B", "a", "C", "D"])
        let nas = Server(address: "nas", chosen: [], known: ["X"])
        let added = [pc10, pc2, nas]
        XCTAssertEqual(Optional<ListSort>.none.sorted(added).map(\.address), ["pc10", "PC2", "nas"])
        XCTAssertEqual(ListSort(column: .name).sorted(added).map(\.address), ["nas", "PC2", "pc10"])
        XCTAssertEqual(ListSort(column: .name, ascending: false).sorted(added).map(\.address), ["pc10", "PC2", "nas"])
        XCTAssertEqual(ListSort(column: .use).sorted(added).map(\.address), ["PC2", "pc10", "nas"])
        XCTAssertEqual(ListSort(column: .name).sorted(["B", "a", "C", "D"], of: pc2), ["a", "B", "C", "D"])
        XCTAssertEqual(ListSort(column: .use).sorted(["D", "B", "a"], of: pc2), ["B", "a", "D"], "checked first, ties stay")
        let users = [Credential(user: "zoe"), Credential(user: "Anna"), Credential(user: "ben")]
        XCTAssertEqual(ListSort(column: .name).sorted(users).map(\.user), ["Anna", "ben", "zoe"])
    }
}

final class AutomaticShareTests: XCTestCase {
    func testServerCheckboxes() {
        var server = Server()
        server.setUsesAll(true, names: ["A", "B"])
        XCTAssertEqual(server.chosen, ["A", "B"])
        XCTAssertTrue(server.connectsAutomatically("B"))

        server.setAllAutomatic(false)
        XCTAssertTrue(server.connectsAutomatically("A"), "turning off the column keeps each share")
        server.setAutomatic(false, share: "a")
        XCTAssertFalse(server.connectsAutomatically("A"))
        server.setChosen(true, share: "C")
        XCTAssertFalse(server.connectsAutomatically("C"), "with a manual share, new ones start manual")

        server.setChosen(false, share: "B")
        XCTAssertFalse(server.usesAllShares, "dropping a share ends use all")
        XCTAssertFalse(server.connectsAutomatically("B"), "a share not used is never automatic")

        server.setAllAutomatic(true)
        XCTAssertTrue(server.connectsAutomatically("A"))
        server.setAutomatic(false, share: "C")
        XCTAssertFalse(server.connectsAllAutomatically)
        XCTAssertTrue(server.connectsAutomatically("A"), "the others stay automatic")
    }

    func testRoundTrip() throws {
        var server = Server()
        server.setUsesAll(true, names: ["A", "B"])
        server.setAutomatic(false, share: "A")
        let decoded = try JSONDecoder().decode(Server.self, from: JSONEncoder().encode(server))
        XCTAssertFalse(decoded.connectsAllAutomatically)
        XCTAssertFalse(decoded.connectsAutomatically("A"))
        XCTAssertTrue(decoded.connectsAutomatically("B"))
    }
}

@MainActor
final class MenuNameTests: XCTestCase {
    func testLongNamesLoseTheirMiddle() {
        XCTAssertEqual(StatusMenu.shortened("C"), "C")
        let long = "Projekte-2026-Kunde-Mueller-Fotos-Archiv-Final"
        let short = StatusMenu.shortened(long)
        XCTAssertEqual(short.count, 32)
        XCTAssertTrue(short.hasPrefix("Projekte-2026-"))
        XCTAssertTrue(short.hasSuffix("Archiv-Final"))
        XCTAssertTrue(short.contains("\u{2026}"))
    }

    func testListedButMissingShareMeansNoAccess() {
        XCTAssertEqual(Mounter.error(for: EACCES), .noAccess)
        XCTAssertEqual(Mounter.error(for: ENOENT), .noSuchShare, "a share the server didn't list is really missing")
        XCTAssertEqual(Mounter.error(for: ENOENT, listed: true), .noAccess)
        XCTAssertEqual(Mounter.error(for: ETIMEDOUT, listed: true), .unreachable)
    }

    func testErrorCodesStayStable() {
        XCTAssertEqual(Mounter.error(for: EEXIST), .mountedElsewhere)
        XCTAssertFalse(ConnectError.mountedElsewhere.message.contains("17"))
        XCTAssertEqual(Mounter.error(for: EAUTH).code, "signIn")
        XCTAssertEqual(Mounter.error(for: -5999), .signIn, "a locked account must stop the retries")
        XCTAssertEqual(Mounter.error(for: 999).code, "mountFailed")
        XCTAssertTrue(Mounter.error(for: 999).message.contains("999"))
    }
}
