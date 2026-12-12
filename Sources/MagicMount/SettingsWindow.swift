import AppKit
import SwiftUI

enum SettingsTab: Int {
    case general, servers, signIns, about
}

/// What Settings asks the app delegate to do.
@MainActor
@Observable
final class SettingsActions {
    let menuBarIconChanged: () -> Void
    let importFile: () -> Void
    let exportFile: () -> Void

    init(menuBarIconChanged: @escaping () -> Void, importFile: @escaping () -> Void, exportFile: @escaping () -> Void) {
        self.menuBarIconChanged = menuBarIconChanged
        self.importFile = importFile
        self.exportFile = exportFile
    }
}

/// The Settings window with toolbar tabs. While it is open, Magic Mount shows in the Dock.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let store: ShareStore
    private let appSettings: AppSettings
    private let actions: SettingsActions
    private let tabs = NSTabViewController()
    private var window: NSWindow?

    init(store: ShareStore, appSettings: AppSettings, onMenuBarIconChange: @escaping () -> Void,
         onImport: @escaping () -> Void, onExport: @escaping () -> Void) {
        self.store = store
        self.appSettings = appSettings
        actions = SettingsActions(menuBarIconChanged: onMenuBarIconChange, importFile: onImport, exportFile: onExport)
    }

    func show(_ tab: SettingsTab) {
        let window = window ?? makeWindow()
        tabs.selectedTabViewItemIndex = tab.rawValue
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    private static let size = NSSize(width: 480, height: 320)

    private func makeWindow() -> NSWindow {
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = []
        addTab(GeneralSettings(), label: String(localized: "General"), symbol: "gearshape")
        addTab(ServersSettings(), label: String(localized: "Servers"), symbol: "server.rack")
        addTab(SignInsSettings(), label: String(localized: "Users"), symbol: "person.badge.key")
        addTab(AboutView(), label: String(localized: "About"), symbol: "info.circle")

        let window = NSWindow(contentViewController: tabs)
        window.setContentSize(Self.size)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.title = String(localized: "Magic Mount Settings")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        return window
    }

    private func addTab(_ view: some View, label: String, symbol: String) {
        // Every tab gets the same size, so the window keeps still when switching.
        let sized = view
            .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
            .environment(store).environment(appSettings).environment(actions)
        let controller = NSHostingController(rootView: sized)
        controller.sizingOptions = []
        controller.preferredContentSize = Self.size
        controller.title = label
        let item = NSTabViewItem(viewController: controller)
        item.label = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        tabs.addTabViewItem(item)
    }
}
