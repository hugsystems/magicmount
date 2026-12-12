import AppKit
import SwiftUI

/// The first window after installing: what Magic Mount does and how to start.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let settings: AppSettings
    private let onAddServer: () -> Void
    private let onImport: () -> Void

    init(settings: AppSettings, onAddServer: @escaping () -> Void, onImport: @escaping () -> Void) {
        self.settings = settings
        self.onAddServer = onAddServer
        self.onImport = onImport
    }

    func show() {
        let view = OnboardingView(
            addServer: { [weak self] in self?.finish(then: self?.onAddServer) },
            importFile: { [weak self] in self?.finish(then: self?.onImport) },
            later: { [weak self] in self?.finish(then: nil) })
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.title = String(localized: "Welcome to Magic Mount")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    private func finish(then action: (() -> Void)?) {
        settings.hasOnboarded = true
        window?.delegate = nil
        window?.close()
        window = nil
        if let action {
            action()
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func windowWillClose(_ notification: Notification) {
        settings.hasOnboarded = true
        NSApp.setActivationPolicy(.accessory)
    }
}

private struct OnboardingView: View {
    let addServer: () -> Void
    let importFile: () -> Void
    let later: () -> Void
    @State private var startsAtLogin = true

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text(verbatim: "Magic Mount")
                .font(.title.bold())
                .padding(.top, 10)
            Text("Your network shares, always connected.")
                .foregroundStyle(.secondary)
                .padding(.top, 2)

            Toggle("Start at Login", isOn: $startsAtLogin)
                .padding(.top, 20)

            HStack {
                Button("Import\u{2026}") { apply(); importFile() }
                    .buttonStyle(.link)
                Spacer()
                Button("Later") { apply(); later() }
                Button("Add Server\u{2026}") { apply(); addServer() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 22)
        }
        .padding(.horizontal, 28)
        .padding(.top, 8)
        .padding(.bottom, 20)
        .frame(width: 420)
    }

    private func apply() {
        try? LoginItem.set(startsAtLogin)
    }
}
