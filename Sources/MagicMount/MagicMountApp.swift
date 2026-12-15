import AppKit
import UniformTypeIdentifiers

/// Plain AppKit, no SwiftUI scenes: SwiftUI's own Settings scene opened an empty
/// window in front of the real one.
@main
enum MagicMountMain {
    @MainActor static func main() {
        // `magicmount status` and friends: the same binary works as the command line tool.
        let arguments = Array(CommandLine.arguments.dropFirst())
        if CLI.isCommand(arguments) { CLI.runClient(arguments) }

        // Typed without a command, the binary opens the app like the Finder does, instead
        // of running a second copy tied to the terminal.
        if isatty(STDIN_FILENO) != 0 || isatty(STDOUT_FILENO) != 0 {
            CLI.openApp()
            exit(0)
        }
        // Only one Magic Mount at a time (`open -n`, a second copy elsewhere): hand over
        // to the running one, which shows its settings as on a reopen.
        if let running = SingleInstance.other() {
            CLI.openApp(at: running.bundleURL)
            exit(0)
        }

        // A closed socket or pipe (a CLI client that gave up, smbutil that ended) must not
        // end the app; writes fail with EPIPE instead.
        signal(SIGPIPE, SIG_IGN)

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

enum SingleInstance {
    static let bundleIdentifier = "systems.hug.magicmount"

    /// Another running Magic Mount, wherever it was started from.
    static func other() -> NSRunningApplication? {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first { $0.processIdentifier != me && !$0.isTerminated }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = ShareStore()
    let appSettings = AppSettings.shared
    private(set) lazy var settings = SettingsWindowController(store: store, appSettings: appSettings,
                                                              onMenuBarIconChange: { [weak self] in self?.statusMenu?.applyVisibility() },
                                                              onImport: { [weak self] in self?.chooseImport() },
                                                              onExport: { [weak self] in self?.chooseExport() })
    private var statusMenu: StatusMenu?
    private var cliServer: CLIServer?
    private var onboarding: OnboardingWindowController?
    private var isTerminating = false

    /// The main menu comes first: a double-clicked file opens before launching finishes,
    /// and its password field needs Edit > Paste.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.make(settings: settings)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = Updater.shared
        statusMenu = StatusMenu(store: store, settings: settings, appSettings: appSettings)
        let runner = CommandRunner(store: store, settings: appSettings,
                                   showSettings: { [weak self] in self?.settings.show($0) },
                                   applyMenuBarIcon: { [weak self] in self?.statusMenu?.applyVisibility() },
                                   checkForUpdates: { Updater.shared.checkForUpdates() })
        cliServer = CLIServer { await runner.run($0) }
        cliServer?.start()

        if !appSettings.hasOnboarded && store.servers.isEmpty {
            let onboarding = OnboardingWindowController(
                settings: appSettings,
                onAddServer: { [weak self] in self?.settings.show(.servers) },
                onImport: { [weak self] in self?.chooseImport() })
            self.onboarding = onboarding
            onboarding.show()
        } else if !appSettings.hasOnboarded {
            appSettings.hasOnboarded = true
        }

        // A hidden icon shows while a window is open. Opened by hand with the icon
        // hidden, Settings opens, so the app is never out of reach.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let closing = name == NSWindow.willCloseNotification ? note.object as? NSWindow : nil
                MainActor.assumeIsolated { self?.updateAppOpen(closing: closing) }
            }
        }
        if !appSettings.showsMenuBarIcon && appSettings.hasOnboarded && !Self.launchedAsLoginItem {
            settings.show(.general)
        }
    }

    /// After an alert or a file panel: they close without `willClose`, so the Dock and
    /// menu bar icons are set again from the windows still open.
    private func finishDialogs() {
        let open = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
        if !open { NSApp.setActivationPolicy(.accessory) }
        updateAppOpen(closing: nil)
    }

    private func updateAppOpen(closing: NSWindow?) {
        statusMenu?.isAppOpen = NSApp.windows.contains {
            $0 !== closing && $0.isVisible && $0.styleMask.contains(.titled)
        }
    }

    /// Opening the app again, from the Finder or the Dock, shows Settings. A hidden
    /// menu bar icon shows while the window is open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settings.show(.servers)
        return false
    }

    private static var launchedAsLoginItem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// A double-clicked `.magicmount` file.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.pathExtension.lowercased() == ConfigFile.fileExtension {
            importFile(url, confirm: true)
        }
    }

    /// Optionally disconnects every share before quitting. Waits at most 10 seconds.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard appSettings.disconnectsOnQuit, store.hasConnectedShare || !store.busy.isEmpty || store.isSigningIn, !isTerminating else {
            cliServer?.stop()
            return .terminateNow
        }
        isTerminating = true
        Log.info("Disconnecting all shares before quitting")
        var replied = false
        let reply = { [weak self] in
            guard !replied else { return }
            replied = true
            self?.cliServer?.stop()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            await self.store.disconnectAllNow()
            reply()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { MainActor.assumeIsolated { reply() } }
        return .terminateLater
    }

    // MARK: Configuration files

    func chooseImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: ConfigFile.fileExtension) ?? .json, .json]
        panel.allowsMultipleSelection = false
        defer { finishDialogs() }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importFile(url, confirm: false)
    }

    func chooseExport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: ConfigFile.fileExtension) ?? .json]
        panel.message = String(localized: "Passwords stay in your keychain.")
        defer { finishDialogs() }
        let choice = PartsChoice(parts: appSettings.exportParts, available: .all, servers: store.exportServers())
        choice.onChange = { [weak choice] parts in
            panel.nameFieldStringValue = Self.fileName(for: parts)
            if let content = panel.contentView { Self.saveButton(in: content)?.isEnabled = choice?.hasChoice ?? false }
        }
        panel.accessoryView = choice.view
        panel.nameFieldStringValue = Self.fileName(for: choice.parts)
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url, choice.hasChoice else { return }
        appSettings.exportParts = choice.parts
        let file = ConfigTransfer.export(choice.parts, store: store, settings: appSettings).keepingProfiles(choice.selection)
        do {
            try file.data().write(to: url, options: .atomic)
            Log.info("Exported \(ConfigTransfer.describe(file)) to \(url.lastPathComponent)")
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// Asks for a user for servers that came without one, and for missing passwords.
    /// Returns what is still missing after "Later".
    private func askForSignIns(after result: ImportResult) -> ImportResult {
        var missing = ImportResult()
        // One question per user name from the file, and one for servers without any.
        var groups: [(user: String?, servers: [String])] = []
        for title in result.needUser {
            let user = result.suggestedUsers[title]
            if let index = groups.firstIndex(where: { $0.user == user }) {
                groups[index].servers.append(title)
            } else {
                groups.append((user, [title]))
            }
        }
        for group in groups {
            let answer = SignInPrompt.ask(servers: group.servers, user: group.user, store: store)
            if let answer, !store.signIn(answer.name, password: answer.password, servers: group.servers.compactMap { result.promptIDs[$0] }) {
                KeychainAlert.show(user: answer.name)
                missing.needUser += group.servers
            } else if answer == nil {
                missing.needUser += group.servers
            }
        }
        for name in result.needPassword {
            guard let credential = store.credential(named: name), !store.hasPassword(credential) else { continue }
            let titles = store.servers(using: credential).map(\.title)
            let answer = SignInPrompt.ask(servers: titles, user: name, store: store)
            if let answer, !store.signIn(answer.name, password: answer.password, servers: store.servers(using: credential).map(\.id), replacing: name) {
                KeychainAlert.show(user: answer.name)
                missing.needPassword.append(name)
            } else if answer == nil {
                missing.needPassword.append(name)
            }
        }
        return missing
    }

    private static func fileName(for parts: ConfigParts) -> String {
        let name = switch parts.subtracting(.users) {
        case .servers: "Magic Mount " + String(localized: "Servers")
        case .settings: "Magic Mount " + String(localized: "Settings")
        default: "Magic Mount"
        }
        return name + "." + ConfigFile.fileExtension
    }

    /// The panel's default button, to grey it out while nothing is chosen.
    private static func saveButton(in view: NSView) -> NSButton? {
        for sub in view.subviews {
            if let button = sub as? NSButton, button.keyEquivalent == "\r" { return button }
            if let found = saveButton(in: sub) { return found }
        }
        return nil
    }

    private func importFile(_ url: URL, confirm _: Bool) {
        defer { finishDialogs() }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        let file: ConfigFile
        do {
            file = try ConfigFile.read(try Data(contentsOf: url))
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "The configuration can't be imported.")
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
        var available: ConfigParts = []
        if file.servers != nil { available.insert(.servers) }
        if file.settings != nil { available.insert(.settings) }
        guard !available.isEmpty else {
            let alert = NSAlert()
            alert.messageText = String(localized: "The configuration can't be imported.")
            alert.informativeText = String(localized: "The file has no servers and no settings.")
            alert.runModal()
            return
        }
        // Always show what comes in, with a checkbox for each part the file has.
        let alert = NSAlert()
        alert.messageText = String(localized: "Import \u{201C}\(url.lastPathComponent)\u{201D}?")
        // Settings start unchecked: a file shouldn't turn on Open at Login unnoticed.
        let choice = PartsChoice(parts: available.subtracting(.settings), available: available, servers: file.servers ?? [])
        if file.servers?.contains(where: \.asksForUser) == true {
            alert.informativeText = String(localized: "You enter the user and password next.")
        }
        alert.accessoryView = choice.view
        let importButton = alert.addButton(withTitle: String(localized: "Import"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        importButton.isEnabled = choice.hasChoice
        choice.onChange = { [weak choice] _ in importButton.isEnabled = choice?.hasChoice ?? false }
        guard alert.runModal() == .alertFirstButtonReturn, choice.hasChoice else { return }

        appSettings.hasOnboarded = true
        let result = ConfigTransfer.importFile(file.keepingProfiles(choice.selection), parts: choice.parts,
                                               store: store, settings: appSettings)
        statusMenu?.applyVisibility()
        // Users and passwords first, then the summary says what is still missing.
        let missing = askForSignIns(after: result)
        var shown = result
        shown.needUser = missing.needUser
        shown.needPassword = missing.needPassword
        let done = NSAlert()
        done.messageText = String(localized: "Configuration Imported")
        done.informativeText = shown.summary
        done.runModal()
        if result.languageChanged {
            let restart = NSAlert()
            restart.messageText = String(localized: "Restart Magic Mount to change the language?")
            restart.addButton(withTitle: String(localized: "Restart"))
            restart.addButton(withTitle: String(localized: "Later"))
            if restart.runModal() == .alertFirstButtonReturn {
                GeneralSettings.relaunch()
                return
            }
        }
        if !missing.needUser.isEmpty || !missing.needPassword.isEmpty {
            settings.show(missing.needUser.isEmpty ? .signIns : .servers)
        } else if choice.parts.contains(.servers) {
            settings.show(.servers)
        } else {
            settings.show(.general)
        }
    }
}

/// Checkboxes for servers with their shares, their user names and settings,
/// below a save panel or in an import alert.
@MainActor
final class PartsChoice: NSObject {
    private(set) var parts: ConfigParts
    /// Chosen shares by server address. A server missing here is left out.
    private(set) var selection: [String: Set<String>] = [:]
    var onChange: ((ConfigParts) -> Void)?
    let view: NSView
    private let hasServers: Bool
    private var partBoxes: [(NSButton, ConfigParts)] = []
    private var serverBoxes: [(NSButton, String)] = []
    private var shareBoxes: [(NSButton, String, String)] = []

    init(parts: ConfigParts, available: ConfigParts, servers: [ConfigFile.Entry] = []) {
        self.parts = parts.intersection(available)
        hasServers = !servers.isEmpty
        for (index, entry) in servers.enumerated() { selection[String(index)] = Set(entry.shares) }
        let stack = Self.column(spacing: 6)
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        view = stack
        super.init()

        if available.contains(.servers) {
            stack.addArrangedSubview(partBox(String(localized: "Servers"), .servers))
            if hasServers {
                let tree = Self.column(spacing: 4)
                for (index, entry) in servers.enumerated() {
                    let title = (ServerAddress(entry.address)?.title ?? entry.address) + " · " + (entry.user ?? entry.signIn.rawValue)
                    let box = NSButton(checkboxWithTitle: title, target: self, action: #selector(toggleServer(_:)))
                    box.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
                    box.state = .on
                    serverBoxes.append((box, String(index)))
                    tree.addArrangedSubview(Self.indented(box, by: 20))
                    for share in entry.shares {
                        let shareBox = NSButton(checkboxWithTitle: share, target: self, action: #selector(toggleShare(_:)))
                        shareBox.state = .on
                        shareBoxes.append((shareBox, String(index), share))
                        tree.addArrangedSubview(Self.indented(shareBox, by: 40))
                    }
                }
                stack.addArrangedSubview(Self.scrolling(tree, maxHeight: 220))
            }
            if available.contains(.users) {
                stack.addArrangedSubview(Self.indented(partBox(String(localized: "With User Names"), .users), by: 20))
            }
        }
        if available.contains(.settings) {
            stack.addArrangedSubview(partBox(String(localized: "Settings"), .settings))
        }
        updateEnabled()
        stack.layoutSubtreeIfNeeded()
        stack.frame.size = stack.fittingSize
    }

    /// Something to save or import: settings, or servers with at least one chosen.
    var hasChoice: Bool {
        parts.contains(.settings) || (parts.contains(.servers) && (!hasServers || !selection.isEmpty))
    }

    private func partBox(_ title: String, _ part: ConfigParts) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: self, action: #selector(togglePart(_:)))
        box.state = parts.contains(part) ? .on : .off
        partBoxes.append((box, part))
        return box
    }

    private func updateEnabled() {
        let on = parts.contains(.servers)
        for (box, part) in partBoxes where part == .users { box.isEnabled = on }
        for (box, _) in serverBoxes { box.isEnabled = on }
        for (box, _, _) in shareBoxes { box.isEnabled = on }
    }

    @objc private func togglePart(_ sender: NSButton) {
        guard let part = partBoxes.first(where: { $0.0 === sender })?.1 else { return }
        if sender.state == .on { parts.insert(part) } else { parts.remove(part) }
        updateEnabled()
        onChange?(parts)
    }

    /// A server on takes all its shares; off leaves it out.
    @objc private func toggleServer(_ sender: NSButton) {
        guard let address = serverBoxes.first(where: { $0.0 === sender })?.1 else { return }
        let on = sender.state == .on
        var shares = Set<String>()
        for (box, owner, share) in shareBoxes where owner == address {
            box.state = on ? .on : .off
            shares.insert(share)
        }
        selection[address] = on ? shares : nil
        onChange?(parts)
    }

    /// A share on brings its server back.
    @objc private func toggleShare(_ sender: NSButton) {
        guard let (_, address, share) = shareBoxes.first(where: { $0.0 === sender }) else { return }
        if sender.state == .on {
            selection[address, default: []].insert(share)
            serverBoxes.first { $0.1 == address }?.0.state = .on
        } else {
            selection[address]?.remove(share)
            // The last share off leaves the server out.
            if selection[address]?.isEmpty == true {
                selection[address] = nil
                serverBoxes.first { $0.1 == address }?.0.state = .off
            }
        }
        onChange?(parts)
    }

    private static func column(spacing: CGFloat) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    private static func indented(_ view: NSView, by indent: CGFloat) -> NSView {
        let row = NSStackView(views: [view])
        row.edgeInsets = NSEdgeInsets(top: 0, left: indent, bottom: 0, right: 0)
        return row
    }

    /// Long lists scroll, so the alert stays on screen.
    private static func scrolling(_ content: NSStackView, maxHeight: CGFloat) -> NSView {
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        guard size.height > maxHeight else { return content }
        let document = FlippedView(frame: NSRect(origin: .zero, size: size))
        content.frame = document.bounds
        document.addSubview(content)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: size.width + 20).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: maxHeight).isActive = true
        return scroll
    }
}

/// Lays out top down, so a scrolled list starts at its first line.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Asks which user signs in to servers that came without one, right after an import.
/// Users already on this Mac are in the list; a new one needs a name and password.
@MainActor
enum SignInPrompt {
    /// Returns the name and password (empty for a user whose password is stored), or nil for "Later".
    static func ask(servers: [String], user: String?, store: ShareStore) -> (name: String, password: String)? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Which user signs in?")
        alert.informativeText = String(localized: "For \(servers.joined(separator: ", ")). The password goes into your keychain.")

        let existing = store.credentials.map(\.user).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let popup = NSPopUpButton()
        popup.addItems(withTitles: existing)
        if !existing.isEmpty { popup.menu?.addItem(.separator()) }
        popup.addItem(withTitle: String(localized: "New User…"))
        let newIndex = popup.numberOfItems - 1
        // The user from the file, or else the one most servers use.
        if let user = user ?? store.mostUsedCredential?.user, let index = existing.firstIndex(of: user) {
            popup.selectItem(at: index)
        } else {
            popup.selectItem(at: newIndex)
        }

        let name = NSTextField(string: existing.contains(user ?? "") ? "" : (user ?? ""))
        name.placeholderString = String(localized: "User Name")
        let password = NSSecureTextField(string: "")
        let stack = NSStackView(views: [popup, name, password])
        stack.orientation = .vertical
        stack.spacing = 8
        for field in [popup, name, password] as [NSView] {
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 240).isActive = true
        }

        /// Save stays grey until the answer is complete.
        func isComplete() -> Bool {
            if let credential = chosen() {
                return store.hasPassword(credential) || !password.stringValue.isEmpty
            }
            return !name.stringValue.trimmingCharacters(in: .whitespaces).isEmpty && !password.stringValue.isEmpty
        }
        func updateSave() {
            alert.buttons.first?.isEnabled = isComplete()
        }
        /// The chosen user from the list, or nil for a new one.
        func chosen() -> Credential? {
            popup.indexOfSelectedItem < existing.count ? store.credential(named: existing[popup.indexOfSelectedItem]) : nil
        }
        func update() {
            let credential = chosen()
            name.isEnabled = credential == nil
            name.isHidden = credential != nil
            // A user already here needs nothing more, unless its password is missing.
            let stored = credential.map(store.hasPassword) ?? false
            password.isHidden = stored
            password.isEnabled = !stored
            password.placeholderString = String(localized: "Password")
            if stored { password.stringValue = "" }
            updateSave()
            stack.layoutSubtreeIfNeeded()
            stack.frame.size = stack.fittingSize
            alert.layout()
        }
        let target = ClosureTarget { update() }
        // `target` is weak on the popup; keep it until the alert is gone.
        defer { withExtendedLifetime(target) {} }
        popup.target = target
        popup.action = #selector(ClosureTarget.fire)
        update()

        alert.accessoryView = stack
        alert.addButton(withTitle: String(localized: "Save"))
        // Escape answers "Later".
        alert.addButton(withTitle: String(localized: "Later")).keyEquivalent = "\u{1b}"
        let typing = [name, password].map { field in
            NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: field,
                                                   queue: .main) { _ in MainActor.assumeIsolated { updateSave() } }
        }
        defer { typing.forEach(NotificationCenter.default.removeObserver) }
        updateSave()
        alert.window.initialFirstResponder = chosen() == nil
            ? (name.stringValue.isEmpty ? name : password)
            : (password.isHidden ? popup : password)
        while alert.runModal() == .alertFirstButtonReturn {
            if let credential = chosen() {
                if store.hasPassword(credential) || !password.stringValue.isEmpty {
                    return (credential.user, password.stringValue)
                }
            } else {
                let entered = name.stringValue.trimmingCharacters(in: .whitespaces)
                if !entered.isEmpty && !password.stringValue.isEmpty {
                    return (entered, password.stringValue)
                }
            }
            NSSound.beep()
        }
        return nil
    }
}

/// Lets a closure be an AppKit control's target.
@MainActor
final class ClosureTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire() { action() }
}

/// The main menu shows while Settings is open. Its Edit menu gives text fields copy and paste.
enum MainMenu {
    @MainActor static func make(settings: SettingsWindowController) -> NSMenu {
        let main = NSMenu()

        let app = NSMenu()
        app.addItem(ActionItem(String(localized: "About Magic Mount")) { settings.show(.about) })
        app.addItem(.separator())
        app.addItem(ActionItem(String(localized: "Settings\u{2026}"), key: ",") { settings.show(.servers) })
        app.addItem(.separator())
        app.addItem(withTitle: String(localized: "Hide Magic Mount"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: String(localized: "Quit Magic Mount"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        add(app, title: "Magic Mount", to: main)

        let edit = NSMenu(title: String(localized: "Edit"))
        edit.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        add(edit, title: edit.title, to: main)

        let window = NSMenu(title: String(localized: "Window"))
        window.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        add(window, title: window.title, to: main)
        NSApp.windowsMenu = window
        return main
    }

    private static func add(_ menu: NSMenu, title: String, to main: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        main.addItem(item)
    }
}
