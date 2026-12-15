import SwiftUI

/// A table of a server's shares with two checkbox columns: use it, connect it
/// automatically. The server row on top switches a whole column; while it is on,
/// the share rows below are greyed out. The same table sits in the server list
/// and in the server editor.
enum ShareMatrix {
    static let columnWidth: CGFloat = 96

    /// Column titles, like the head of a spreadsheet.
    /// With `sort`, a click on a title sorts the list.
    struct Titles: View {
        var sort: Binding<ListSort?>?

        var body: some View {
            HStack(spacing: 0) {
                if let sort {
                    SortTitle(title: "Name", column: .name, sort: sort, alignment: .leading)
                    SortTitle(title: "Use", column: .use, sort: sort).frame(width: ShareMatrix.columnWidth)
                    SortTitle(title: "Auto-Mount", column: .auto, sort: sort).frame(width: ShareMatrix.columnWidth)
                } else {
                    Text("Name").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Use").frame(width: ShareMatrix.columnWidth)
                    Text("Auto-Mount").frame(width: ShareMatrix.columnWidth)
                }
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
        }
    }

    struct ServerRow: View {
        @Environment(ShareStore.self) private var store
        @Binding var server: Server
        let names: [String]

        var body: some View {
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text(verbatim: server.title.isEmpty ? "Server" : store.profileName(server)).fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(store.profileName(server))
                    if server.needsUser {
                        Text("User Missing").foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Toggle("Use", isOn: Binding {
                    server.usesAllShares
                } set: { isOn in
                    server.setUsesAll(isOn, names: names)
                })
                .labelsHidden()
                .frame(width: ShareMatrix.columnWidth)
                Toggle("Auto-Mount", isOn: Binding {
                    server.connectsAllAutomatically
                } set: { isOn in
                    server.setAllAutomatic(isOn)
                })
                .labelsHidden()
                .frame(width: ShareMatrix.columnWidth)
            }
            .toggleStyle(.checkbox)
        }
    }

    struct Row: View {
        @Environment(ShareStore.self) private var store
        @Binding var server: Server
        let name: String

        var body: some View {
            HStack(spacing: 0) {
                IconRow {
                    Text(verbatim: name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(name)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if store.servers.contains(where: { $0.id == server.id && $0.address == server.address &&
                    $0.credentialID == server.credentialID && $0.signsInAsGuest == server.signsInAsGuest }),
                   store.state(of: ServerShare(serverID: server.id, name: name, url: nil)) == .noAccess {
                    Label("No Access", systemImage: "lock")
                        .foregroundStyle(.secondary)
                        .frame(width: ShareMatrix.columnWidth * 2)
                } else {
                    Toggle(name, isOn: ShareMatrix.use(name, of: $server))
                        .labelsHidden()
                        .disabled(server.usesAllShares)
                        .frame(width: ShareMatrix.columnWidth)
                    Toggle(name, isOn: ShareMatrix.automatic(name, of: $server))
                        .labelsHidden()
                        .disabled(server.connectsAllAutomatically || !server.isChosen(name))
                        .frame(width: ShareMatrix.columnWidth)
                }
            }
            .toggleStyle(.checkbox)
        }
    }

    static func use(_ name: String, of server: Binding<Server>) -> Binding<Bool> {
        Binding {
            server.wrappedValue.isChosen(name)
        } set: { isOn in
            server.wrappedValue.setChosen(isOn, share: name)
        }
    }

    static func automatic(_ name: String, of server: Binding<Server>) -> Binding<Bool> {
        Binding {
            server.wrappedValue.connectsAutomatically(name)
        } set: { isOn in
            server.wrappedValue.setAutomatic(isOn, share: name)
        }
    }

    /// Every share the server ever listed, plus chosen ones added by name.
    static func names(of server: Server, found: [String] = []) -> [String] {
        var names: [String] = []
        for name in found + server.known + server.chosen where !Server.list(names, contains: name) {
            names.append(name)
        }
        return names
    }
}

/// A name with a fixed-width icon column in front, so every name in a list starts
/// at the same point. Without an icon the column shows a \u{2514}, tying the row to
/// the one above.
struct IconRow<Content: View>: View {
    static var iconWidth: CGFloat { 20 }
    var systemImage: String?
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if let systemImage {
                    Image(systemName: systemImage)
                } else {
                    Branch()
                }
            }
            .frame(width: Self.iconWidth, height: 16)
            content
        }
    }
}

private struct Branch: View {
    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 9.5, y: 0))
            path.addLine(to: CGPoint(x: 9.5, y: 8.5))
            path.addLine(to: CGPoint(x: 20, y: 8.5))
        }
        .stroke(Color.secondary.opacity(0.6), lineWidth: 1)
    }
}
