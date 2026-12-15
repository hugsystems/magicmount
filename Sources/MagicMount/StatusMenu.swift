import AppKit
import Observation

/// The menu bar item: shares by server, each with its state, plus a few commands.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let store: ShareStore
    private let settings: SettingsWindowController
    private let appSettings: AppSettings
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var isOpen = false

    init(store: ShareStore, settings: SettingsWindowController, appSettings: AppSettings) {
        self.store = store
        self.settings = settings
        self.appSettings = appSettings
        super.init()
        menu.delegate = self
        // No room for checkmarks: the server starts at the left edge, like in Settings.
        menu.showsStateColumn = false
        statusItem.menu = menu
        statusItem.behavior = .removalAllowed
        applyVisibility()
        observe()
    }

    /// "Show Menu Bar Icon" off hides it, except while the app has a window open.
    func applyVisibility() {
        statusItem.isVisible = appSettings.showsMenuBarIcon || isAppOpen
    }

    /// While Settings or another window is open, the icon shows even when it is turned off.
    var isAppOpen = false {
        didSet { applyVisibility() }
    }

    /// Updates the icon, and the open menu, whenever shares or states change.
    private func observe() {
        withObservationTracking {
            statusItem.button?.image = Self.icon(for: store.health)
            statusItem.button?.toolTip = Self.toolTip(for: store.health)
            _ = store.states
            _ = store.servers
            _ = store.credentials
            _ = store.externalMounts
            _ = store.isSigningIn
            _ = appSettings.serverSort
            _ = store.serverErrors
            _ = store.busy
            _ = store.unreachable
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.isOpen { self.build() }
                self.observe()
            }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        build()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        store.refresh()
    }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
    }

    private func build() {
        menu.removeAllItems()
        if store.isSigningIn {
            menu.addItem(disabled(String(localized: "Requesting ticket\u{2026}")))
        }
        if store.servers.isEmpty && store.externalMounts.isEmpty {
            menu.addItem(disabled(String(localized: "No Servers")))
        }
        // Same order as the table in Settings.
        let sort = appSettings.serverSort
        for (index, server) in sort.sorted(store.servers).enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            menu.addItem(serverItem(for: server))
            if let error = store.serverErrors[server.id] {
                menu.addItem(disabled(error.message))
                if store.rejectedPassword.contains(server.id), let credential = store.credential(for: server) {
                    menu.addItem(ActionItem(String(localized: "Change Password\u{2026}")) { [weak self] in
                        self?.store.editingCredential = credential
                        self?.settings.show(.signIns)
                    })
                }
            } else if store.unreachable.contains(server.id) {
                menu.addItem(disabled(String(localized: "Not reachable on this network")))
            }
            let order = sort.sorted(server.chosen, of: server)
            let visible = store.shares(of: server)
                .filter { store.state(of: $0) != .noAccess }
                .sorted { a, b in
                    (order.firstIndex(of: a.name) ?? .max) < (order.firstIndex(of: b.name) ?? .max)
                }
            if visible.isEmpty, !store.busy.contains(server.id), store.serverErrors[server.id] == nil {
                let shares = store.shares(of: server)
                let noAccess = !shares.isEmpty && shares.allSatisfy { store.state(of: $0) == .noAccess }
                menu.addItem(disabled(noAccess ? String(localized: "No Access") : String(localized: "No Shares")))
            }
            for share in visible {
                menu.addItem(item(for: share))
            }
        }

        if !store.externalMounts.isEmpty {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            menu.addItem(Self.externalShares(store.externalMounts, credentials: store.credentials) { [weak self] mount, user in
                guard let self, !self.store.adopt(mount, credential: user) else { return }
                self.store.refresh()
                let alert = NSAlert()
                alert.messageText = String(localized: "Magic Mount couldn't add this share.")
                alert.informativeText = String(localized: "Check the connection and the account for this server.")
                alert.runModal()
            })
        }

        menu.addItem(.separator())
        let connectAll = ActionItem(String(localized: "Connect All")) { [weak self] in self?.store.connectAll() }
        connectAll.isEnabled = !store.servers.isEmpty
        menu.addItem(connectAll)
        let disconnectAll = ActionItem(String(localized: "Disconnect All")) { [weak self] in self?.store.disconnectAll() }
        disconnectAll.isEnabled = store.hasConnectedShare || !store.busy.isEmpty || store.isSigningIn
        menu.addItem(disconnectAll)

        menu.addItem(.separator())
        let sidebarAll = ActionItem(String(localized: "Add All to Favorites\u{2026}")) { [weak self] in
            guard let self else { return }
            SidebarHelp.show(self.store.allShares.compactMap { share in
                if case .connected(let mountPoint) = self.store.state(of: share) { mountPoint } else { nil }
            })
        }
        sidebarAll.isEnabled = store.hasConnectedShare
        menu.addItem(sidebarAll)

        menu.addItem(.separator())
        // Only needed to get started; later, servers are added in Settings.
        if store.servers.isEmpty {
            menu.addItem(ActionItem(String(localized: "Add Server\u{2026}")) { [weak self] in
                self?.store.editingServer = Server()
                self?.settings.show(.servers)
            })
        }
        menu.addItem(ActionItem(String(localized: "Settings\u{2026}"), key: ",") { [weak self] in
            self?.settings.show(.servers)
        })
        menu.addItem(.separator())
        menu.addItem(ActionItem(String(localized: "Quit Magic Mount"), key: "q") {
            NSApp.terminate(nil)
        })
        menu.autoenablesItems = false
    }

    static func externalShares(_ mounts: [Volumes.Mount], credentials: [Credential],
                               adopt: @escaping (Volumes.Mount, Credential?) -> Void) -> NSMenuItem {
        let root = NSMenuItem(title: String(localized: "External Shares"), action: nil, keyEquivalent: "")
        let list = NSMenu()
        list.autoenablesItems = false
        root.submenu = list
        for mount in mounts {
            let host = mount.host.contains(":") ? "[\(mount.host)]" : mount.host
            let port = mount.port.map { ":\($0)" } ?? ""
            let title = "\(host)\(port)/\(mount.share)"
            let item = NSMenuItem(title: shortened(title, limit: 48), action: nil, keyEquivalent: "")
            item.toolTip = title
            let details = NSMenu()
            details.autoenablesItems = false
            item.submenu = details
            list.addItem(item)

            let account = mount.user.map { String(localized: "Signed in as \($0)") } ?? String(localized: "Unknown User")
            details.addItem(.sectionHeader(title: account))
            details.addItem(.sectionHeader(title: String(localized: "Mounted at \(mount.mountPoint.path)")))
            details.addItem(ActionItem(String(localized: "Open in Finder")) { NSWorkspace.shared.open(mount.mountPoint) })
            details.addItem(.separator())
            details.addItem(ActionItem(String(localized: "Manage Without a Saved Account")) { adopt(mount, nil) })
            for user in credentials where mount.matchesAccount(user) {
                details.addItem(ActionItem(String(localized: "Manage as \(user.trimmedUser)")) { adopt(mount, user) })
            }
        }
        return root
    }

    /// The server as a small grey heading over its shares, without options.
    private func serverItem(for server: Server) -> NSMenuItem {
        let profile = store.profileName(server)
        let title = Self.shortened(profile)
        let item = NSMenuItem.sectionHeader(title: title)
        if title != profile { item.toolTip = profile }
        return item
    }

    private func item(for share: ServerShare) -> NSMenuItem {
        let state = store.state(of: share)
        let item = NSMenuItem(title: Self.shortened(share.name), action: nil, keyEquivalent: "")
        if item.title != share.name { item.toolTip = share.name }
        // Connected shares in normal text, others grey. Problems show as a dot on
        // the drive, like on the menu bar icon: red when it failed, orange while it waits.
        let color: NSColor = state.isConnected ? .labelColor : .secondaryLabelColor
        let dot: NSColor? = if case .failed = state { .systemRed } else if store.isWaiting(share) { .systemOrange } else { nil }
        item.image = dot.map(Self.shareIcon(dot:)) ?? Self.shareIcon
        item.attributedTitle = NSAttributedString(string: item.title, attributes: [.foregroundColor: color])
        let submenu = NSMenu()
        switch state {
        case .connected(let mountPoint):
            submenu.addItem(ActionItem(String(localized: "Disconnect")) { [weak self] in self?.store.disconnect(share) })
            submenu.addItem(ActionItem(String(localized: "Open in Finder")) { NSWorkspace.shared.open(mountPoint) })
        case .connecting:
            submenu.addItem(disabled(String(localized: "Connecting\u{2026}")))
        case .failed(let error):
            submenu.addItem(disabled(error.message))
            submenu.addItem(ActionItem(String(localized: "Try Again")) { [weak self] in self?.store.connect(share) })
        case .disconnected, .noAccess:
            submenu.addItem(ActionItem(String(localized: "Connect")) { [weak self] in self?.store.connect(share) })
        }
        if let server = store.server(for: share) {
            submenu.addItem(.separator())
            let auto = ActionItem(String(localized: "Auto-Mount")) { [weak self] in
                self?.store.setAutomatic(!server.connectsAutomatically(share.name), share: share)
            }
            auto.state = server.connectsAutomatically(share.name) ? .on : .off
            submenu.addItem(auto)
        }
        if case .connected(let mountPoint) = state {
            submenu.addItem(.separator())
            submenu.addItem(ActionItem(String(localized: "Add to Favorites\u{2026}")) { SidebarHelp.show(mountPoint) })
        }
        submenu.autoenablesItems = false
        item.submenu = submenu
        return item
    }

    /// Long names lose their middle, so the menu keeps its width: "Projekte…Archiv".
    static func shortened(_ name: String, limit: Int = 32) -> String {
        guard name.count > limit else { return name }
        let head = (limit - 1) / 2
        return String(name.prefix(head)) + "\u{2026}" + String(name.suffix(limit - 1 - head))
    }

    private static let iconSize = NSSize(width: 18, height: 16)

    private static let shareIcon = icon("externaldrive.connected.to.line.below")

    /// The share's drive with a colored dot, the same dot as on the menu bar icon.
    private static func shareIcon(dot color: NSColor) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: "externaldrive.connected.to.line.below",
                                   accessibilityDescription: nil) else { return nil }
        let image = NSImage(size: iconSize, flipped: false) { rect in
            let tinted = symbol.withSymbolConfiguration(.init(paletteColors: [.labelColor])) ?? symbol
            let size = symbol.size
            tinted.draw(in: NSRect(x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2,
                                   width: size.width, height: size.height))
            // Smaller than on the menu bar icon, so the small drive stays readable.
            drawDot(color, in: rect, diameter: 5, gap: 1)
            return true
        }
        image.isTemplate = false
        return image
    }

    /// A small dot in the top right corner, with a gap cut out around it.
    private static func drawDot(_ color: NSColor, in rect: NSRect, diameter: CGFloat = 7, gap: CGFloat = 1.5) {
        let dot = NSRect(x: rect.maxX - diameter, y: rect.maxY - diameter, width: diameter, height: diameter)
        NSGraphicsContext.current?.compositingOperation = .clear
        NSBezierPath(ovalIn: dot.insetBy(dx: -gap, dy: -gap)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        color.setFill()
        NSBezierPath(ovalIn: dot).fill()
    }

    /// A symbol centred in a fixed box, so names after different symbols line up.
    private static func icon(_ name: String) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let image = NSImage(size: iconSize, flipped: false) { rect in
            let size = symbol.size
            symbol.draw(in: NSRect(x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2,
                                   width: size.width, height: size.height))
            return true
        }
        image.isTemplate = true
        return image
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// Always the same drive. A red dot when something needs you, orange while an
    /// automatic share waits for its server.
    private static func icon(for health: ShareStore.Health) -> NSImage? {
        guard let base = NSImage(systemSymbolName: "externaldrive.connected.to.line.below",
                                 accessibilityDescription: "Magic Mount")?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular)) else { return nil }
        guard health != .fine else {
            base.isTemplate = true
            return base
        }
        let color: NSColor = health == .problem ? .systemRed : .systemOrange
        let size = NSSize(width: max(base.size.width, 18), height: max(base.size.height, 16))
        let image = NSImage(size: size, flipped: false) { rect in
            // The drive in the menu bar's text color (resolved per appearance), then the dot.
            let tinted = base.withSymbolConfiguration(.init(paletteColors: [.labelColor])) ?? base
            let origin = NSPoint(x: (rect.width - base.size.width) / 2, y: (rect.height - base.size.height) / 2)
            tinted.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            drawDot(color, in: rect)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Magic Mount"
        return image
    }

    private static func toolTip(for health: ShareStore.Health) -> String {
        switch health {
        case .fine: "Magic Mount"
        case .waiting: String(localized: "Magic Mount: waiting for a server")
        case .problem: String(localized: "Magic Mount: a share couldn't connect")
        }
    }
}

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, key: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func run() {
        handler()
    }
}

private extension NSFont {
    var bold: NSFont {
        NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask)
    }
}
