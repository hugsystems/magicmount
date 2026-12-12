import ServiceManagement
import SwiftUI

struct GeneralSettings: View {
    @Environment(AppSettings.self) private var appSettings
    @Environment(SettingsActions.self) private var actions
    @State private var startsAtLogin = LoginItem.isEnabled
    @State private var asksToRestart = false
    @State private var checksForUpdates = Updater.shared.checksAutomatically

    var body: some View {
        @Bindable var appSettings = appSettings
        Form {
            Section {
                Toggle("Start at Login", isOn: $startsAtLogin)
                    .onChange(of: startsAtLogin) { _, enabled in
                        do { try LoginItem.set(enabled) } catch { startsAtLogin = LoginItem.isEnabled }
                    }
                Toggle("Disconnect on Quit", isOn: $appSettings.disconnectsOnQuit)
                Toggle("Disconnect When Unreachable", isOn: $appSettings.disconnectsWhenLost)
                Toggle("Show Menu Bar Icon", isOn: $appSettings.showsMenuBarIcon)
                    .onChange(of: appSettings.showsMenuBarIcon) { _, _ in actions.menuBarIconChanged() }
                if Updater.shared.isAvailable {
                    Toggle("Check for Updates Automatically", isOn: $checksForUpdates)
                        .onChange(of: checksForUpdates) { _, isOn in Updater.shared.checksAutomatically = isOn }
                    HStack {
                        Spacer()
                        Button("Check for Updates\u{2026}") { Updater.shared.checkForUpdates() }
                    }
                }
            }
            Section {
                Picker("Language", selection: $appSettings.language) {
                    Text("System").tag(AppSettings.Language.system)
                    Text(verbatim: "Deutsch").tag(AppSettings.Language.de)
                    Text(verbatim: "English").tag(AppSettings.Language.en)
                }
                .onChange(of: appSettings.language) { _, _ in asksToRestart = true }
            }
            Section {
                HStack {
                    Text("Configuration")
                    Spacer()
                    Button("Import\u{2026}") { actions.importFile() }
                    Button("Export\u{2026}") { actions.exportFile() }
                }
            }
            Section {
                HStack {
                    Spacer()
                    Button("Quit Magic Mount") { NSApplication.shared.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .alert("Restart Magic Mount to change the language?", isPresented: $asksToRestart) {
            Button("Restart") { Self.relaunch() }
            Button("Later", role: .cancel) {}
        }
    }
}

extension GeneralSettings {
    /// Quits and opens the app again once it is gone.
    static func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"",
                          "sh", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }
}

/// A list with + and − below it, as in System Settings. It grows with its rows and
/// only scrolls when the screen is too small. Each row has a visible edit button;
/// a double click edits too.
private struct EditableList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    @Binding var selection: Item.ID?
    let emptyText: LocalizedStringKey
    let addHelp: String.LocalizationValue
    let onAdd: () -> Void
    let onEdit: (Item) -> Void
    let onRemove: (Item) -> Void
    /// The question before removing, like in the editor.
    let removalTitle: (Item) -> String
    /// Column titles above the rows.
    var header: AnyView?
    @ViewBuilder let row: (Item) -> Row

    private static var editWidth: CGFloat { 92 }
    @State private var removing: Item?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let header, !items.isEmpty {
                HStack(spacing: 8) {
                    header
                    Color.clear.frame(width: Self.editWidth, height: 1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
            }
            ScrollView {
                VStack(spacing: 0) {
                    if items.isEmpty {
                        Text(emptyText)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 80)
                    }
                    ForEach(items) { item in
                        if item.id != items.first?.id { Divider().padding(.leading, 12) }
                        rowView(item)
                    }
                }
                .padding(4)
            }
            .frame(maxHeight: .infinity)

            Divider()
            HStack(spacing: 0) {
                BarButton(symbol: "plus", label: String(localized: addHelp), action: onAdd)
                Divider().frame(height: 16)
                BarButton(symbol: "minus", label: String(localized: "Remove")) { removing = item(selection) }
                    .disabled(selection == nil)
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(4)
        }
        .background(.background)
        .clipShape(.rect(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
        .confirmationDialog(removing.map(removalTitle) ?? "", isPresented: Binding {
            removing != nil
        } set: { if !$0 { removing = nil } }, presenting: removing) { item in
            Button("Remove", role: .destructive) { onRemove(item) }
        }
    }

    private func rowView(_ item: Item) -> some View {
        let isSelected = selection == item.id
        return HStack(alignment: .top, spacing: 8) {
            row(item)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Edit\u{2026}") { onEdit(item) }
                .controlSize(.small)
                .frame(width: Self.editWidth, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onEdit(item) }
        .onTapGesture { selection = item.id }
        .contextMenu {
            Button("Edit\u{2026}") { onEdit(item) }
            Button("Remove\u{2026}") { removing = item }
        }
    }

    private func item(_ id: Item.ID?) -> Item? {
        items.first { $0.id == id }
    }

}

struct ServersSettings: View {
    @Environment(ShareStore.self) private var store
    @Environment(AppSettings.self) private var appSettings
    @State private var selection: Server.ID?
    /// The order from the last sort. A click on a checkbox doesn't move its row;
    /// the list sorts again when it opens or the sort changes.
    @State private var order: [Server.ID] = []
    @State private var shareOrder: [Server.ID: [String]] = [:]

    var body: some View {
        @Bindable var store = store
        @Bindable var appSettings = appSettings
        VStack(alignment: .leading, spacing: 12) {
            EditableList(items: orderedServers, selection: $selection,
                         emptyText: "Click + to add a server.",
                         addHelp: "Add Server",
                         onAdd: { store.editingServer = Server() },
                         onEdit: { store.editingServer = $0 },
                         onRemove: { store.remove($0) },
                         removalTitle: { String(localized: "Remove \u{201C}\($0.title)\u{201D}?") },
                         header: AnyView(ShareMatrix.Titles(sort: $appSettings.serverSort))) { server in
                // Like the menu: the server on top, its shares below, each with
                // checkboxes that take effect right away.
                let binding = binding(for: server)
                let names = orderedNames(of: server)
                VStack(alignment: .leading, spacing: 4) {
                    ShareMatrix.ServerRow(server: binding, names: names)
                    if names.isEmpty {
                        Text(ShareMatrix.names(of: server).isEmpty ? LocalizedStringKey("No Shares") : LocalizedStringKey("No Access"))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(names, id: \.self) { name in
                        ShareMatrix.Row(server: binding, name: name)
                    }
                }
            }
        }
        .padding(20)
        .sheet(item: $store.editingServer) { server in
            ServerEditor(server: server)
        }
        .onAppear(perform: sortAgain)
        .onChange(of: appSettings.serverSort) { sortAgain() }
        .onChange(of: store.servers.map(\.id)) { sortAgain() }
    }

    private func sortAgain() {
        let sort = appSettings.serverSort
        order = sort.sorted(store.servers).map(\.id)
        shareOrder = Dictionary(store.servers.map { ($0.id, sort.sorted(ShareMatrix.names(of: $0), of: $0)) }) { a, _ in a }
    }

    private var orderedServers: [Server] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }) { a, _ in a }
        return store.servers.enumerated()
            .sorted { (rank[$0.element.id] ?? order.count + $0.offset) < (rank[$1.element.id] ?? order.count + $1.offset) }
            .map(\.element)
    }

    /// New shares, found since the last sort, go to the end.
    /// Like the menu: shares this account may not open stay out of the list.
    private func orderedNames(of server: Server) -> [String] {
        let all = ShareMatrix.names(of: server).filter { name in
            store.state(of: ServerShare(serverID: server.id, name: name, url: nil)) != .noAccess
        }
        let sorted = (shareOrder[server.id] ?? []).filter { Server.list(all, contains: $0) }
        return sorted + all.filter { !Server.list(sorted, contains: $0) }
    }

    /// Changes in the list save right away.
    private func binding(for server: Server) -> Binding<Server> {
        Binding {
            store.servers.first { $0.id == server.id } ?? server
        } set: { changed in
            store.updateShares(changed)
        }
    }
}

struct SignInsSettings: View {
    @Environment(ShareStore.self) private var store
    @Environment(AppSettings.self) private var appSettings
    @State private var selection: Credential.ID?

    var body: some View {
        @Bindable var store = store
        @Bindable var appSettings = appSettings
        VStack(alignment: .leading, spacing: 12) {
            EditableList(items: appSettings.userSort.sorted(store.credentials), selection: $selection,
                         emptyText: "Click + to add a user.",
                         addHelp: "Add User",
                         onAdd: { store.editingCredential = Credential() },
                         onEdit: { store.editingCredential = $0 },
                         onRemove: { store.remove($0) },
                         removalTitle: { String(localized: "Remove \u{201C}\($0.user)\u{201D}?") },
                         header: AnyView(SortTitle(title: "Name", column: .name, sort: $appSettings.userSort,
                                                   alignment: .leading)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary))) { credential in
                VStack(alignment: .leading, spacing: 3) {
                    Text(credential.user).fontWeight(.semibold)
                    let servers = store.servers(using: credential).map(\.title)
                    if !servers.isEmpty {
                        // One after another, wrapping only when the line is full.
                        Text(verbatim: servers.joined(separator: ", "))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(20)
        .sheet(item: $store.editingCredential) { credential in
            CredentialEditor(credential: credential)
        }
    }
}

struct AboutView: View {
    @Environment(ShareStore.self) private var store
    @State private var copied = false
    private let info = Bundle.main.infoDictionary ?? [:]

    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text(verbatim: "Magic Mount")
                .font(.title.bold())
            Text("Version \(info["CFBundleShortVersionString"] as? String ?? "") (\(info["CFBundleVersion"] as? String ?? ""))")
                .foregroundStyle(.secondary)
            HStack {
                Button("Show Log") { Log.show() }
                Button(copied ? "Copied" : "Copy Diagnostics") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(store.diagnostics(), forType: .string)
                    copied = true
                }
            }
            .padding(.top, 8)
            Text(copyright)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
        .padding(24)
    }

    /// "© 2026 hug.systems" with the name as a link.
    private var copyright: AttributedString {
        var text = AttributedString(info["NSHumanReadableCopyright"] as? String ?? "")
        if let range = text.range(of: "hug.systems") {
            text[range].link = URL(string: "https://hug.systems")
        }
        return text
    }
}

/// The + and − below a list. AppKit, because SwiftUI's borderless icon buttons
/// don't pass their accessibility label on to VoiceOver.
private struct BarButton: NSViewRepresentable {
    let symbol: String
    let label: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
        let button = NSButton(image: image, target: context.coordinator, action: #selector(Coordinator.click))
        button.isBordered = false
        button.bezelStyle = .smallSquare
        button.setAccessibilityLabel(label)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        button.isEnabled = isEnabled
        button.setAccessibilityLabel(label)
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func click() { action() }
    }
}
