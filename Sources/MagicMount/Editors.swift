import AppKit
import SwiftUI

/// Title, form and buttons of a sheet, like the dialogs in the Windows App settings.
private struct EditorSheet<Content: View>: View {
    let title: LocalizedStringKey
    let isNew: Bool
    let canSave: Bool
    let removalTitle: String
    let onSave: () -> Void
    let onRemove: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.title3.bold())
                .padding([.horizontal, .top], 20)
            Form { content }
                .formStyle(.grouped)
            HStack {
                if !isNew {
                    Button("Remove\u{2026}", role: .destructive) { confirmsRemoval = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? LocalizedStringKey("Add") : "Save") {
                    onSave()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .confirmationDialog(removalTitle, isPresented: $confirmsRemoval) {
            Button("Remove", role: .destructive) {
                onRemove()
                dismiss()
            }
        }
    }
}

/// User name and password. Used in both editors.
struct CredentialFields: View {
    @Binding var credential: Credential
    @Binding var password: String
    let hasSavedPassword: Bool

    var body: some View {
        TextField("User Name", text: $credential.user,
                  prompt: Text(verbatim: "name, DOMAIN\\name"))
        SecureField("Password", text: $password, prompt: hasSavedPassword ? Text("Saved") : Text("Required"))
    }
}

struct ServerEditor: View {
    @Environment(ShareStore.self) private var store
    @State private var server: Server
    @State private var found: [String] = []
    @State private var searching = false
    @State private var searchError: String?
    @State private var extraShare = ""
    /// A user created right here, saved together with the server.
    @State private var newUser: Credential?
    @State private var newPassword = ""
    private let isNew: Bool

    /// Tags of the "Guest" and "New User…" entries in the picker.
    private static let guestTag = UUID()
    private static let newUserTag = UUID()

    init(server: Server) {
        _server = State(initialValue: server)
        isNew = server.address.isEmpty
    }

    private var credential: Credential? {
        newUser ?? store.credentials.first { $0.id == server.credentialID }
    }

    /// Shares to show: what the server lists, plus chosen ones it no longer lists.
    private var shareNames: [String] {
        ShareMatrix.names(of: server, found: found)
    }

    private var canSave: Bool {
        server.parsedAddress != nil && (newUser?.isComplete(password: newPassword, hasSavedPassword: false) ?? true)
    }

    var body: some View {
        EditorSheet(title: isNew ? "Add Server" : "Edit Server", isNew: isNew, canSave: canSave,
                    removalTitle: String(localized: "Remove \u{201C}\(server.title)\u{201D}?"),
                    onSave: save, onRemove: { store.remove(server) }) {
            Section {
                TextField("Server", text: $server.address, prompt: Text("Host name or IP address"))
                Picker("Sign In", selection: userSelection) {
                    Text(verbatim: "macOS").tag(Credential.ID?.none)
                    Text("Guest").tag(Credential.ID?.some(Self.guestTag))
                    Divider()
                    ForEach(store.credentials) { credential in
                        Text(credential.user).tag(Credential.ID?.some(credential.id))
                    }
                    Divider()
                    Text("New User\u{2026}").tag(Credential.ID?.some(Self.newUserTag))
                }
                if newUser != nil {
                    CredentialFields(credential: Binding { newUser ?? Credential() } set: { newUser = $0 },
                                     password: $newPassword, hasSavedPassword: false)
                }
            }

            Section {
                if let searchError, !searching {
                    Text(searchError).foregroundStyle(.secondary)
                } else if shareNames.isEmpty, !searching {
                    Text("No Shares").foregroundStyle(.secondary)
                }
                if !shareNames.isEmpty {
                    ShareMatrix.Titles()
                    ShareMatrix.ServerRow(server: $server, names: shareNames)
                }
                ForEach(shareNames, id: \.self) { name in
                    ShareMatrix.Row(server: $server, name: name)
                }
                HStack {
                    TextField("Add Share", text: $extraShare, prompt: Text("Add share by name"))
                        .labelsHidden()
                        .onSubmit(addExtraShare)
                    Button("Add", action: addExtraShare)
                        .disabled(extraShare.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                HStack {
                    Text("Shares")
                    Spacer()
                    // While searching, a small spinner takes the button's place.
                    if searching {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel(Text("Looking for Shares\u{2026}"))
                    } else {
                        Button("Search Again") { Task { await search() } }
                            .buttonStyle(.link)
                            .disabled(server.parsedAddress == nil)
                    }
                }
            }
        }
        .frame(width: 460)
        .frame(maxHeight: SheetSize.maxHeight)
        .onAppear(perform: chooseDefaultUser)
        .task(id: SearchKey(address: server.address, credentialID: server.credentialID, guest: server.signsInAsGuest)) {
            // Wait until the user stops typing.
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await search()
        }
    }

    private struct SearchKey: Equatable {
        let address: String
        let credentialID: Credential.ID?
        let guest: Bool
    }

    private var userSelection: Binding<Credential.ID?> {
        Binding {
            if newUser != nil { return Self.newUserTag }
            return server.signsInAsGuest ? Self.guestTag : server.credentialID
        } set: { id in
            server.usesGuest = id == Self.guestTag
            if id == Self.newUserTag {
                newUser = Credential()
                newPassword = ""
                server.credentialID = nil
            } else {
                newUser = nil
                server.credentialID = id == Self.guestTag ? nil : id
            }
        }
    }

    /// A new server signs in with a user: the only one there is, with several the one
    /// the most recently added server uses, and without any a new one.
    private func chooseDefaultUser() {
        guard isNew, server.credentialID == nil, !server.usesGuest, newUser == nil else { return }
        let lastUsed = store.servers.last(where: { $0.credentialID != nil })?.credentialID
        if let id = lastUsed ?? store.credentials.last?.id {
            server.credentialID = id
        } else {
            newUser = Credential()
            newPassword = ""
        }
    }

    private func addExtraShare() {
        let name = extraShare.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "/\\")))
        guard !name.isEmpty else { return }
        if !Server.list(server.chosen, contains: name) { server.setChosen(true, share: name) }
        if !Server.list(server.known, contains: name) { server.known.append(name) }
        extraShare = ""
    }

    private func save() {
        if let newUser {
            guard store.save(newUser, password: newPassword) else { return KeychainAlert.show(user: newUser.user) }
            server.credentialID = newUser.id
            server.usesGuest = false
        }
        store.save(server)
    }

    private func search() async {
        guard server.parsedAddress != nil else {
            found = []
            searchError = nil
            return
        }
        searching = true
        searchError = nil
        let result = await store.findShares(on: server, credential: credential,
                                            password: newUser == nil ? nil : newPassword)
        guard !Task.isCancelled else { return }
        searching = false
        switch result {
        case .success(let names):
            found = names
            server.merge(found: names)
        case .failure(let error):
            found = []
            searchError = error.message
        }
    }
}

struct CredentialEditor: View {
    @Environment(ShareStore.self) private var store
    @State private var credential: Credential
    @State private var password = ""
    private let isNew: Bool
    private let hasSavedPassword: Bool

    init(credential: Credential) {
        _credential = State(initialValue: credential)
        isNew = credential.user.isEmpty
        hasSavedPassword = Keychain.hasPassword(for: credential.id)
    }

    var body: some View {
        EditorSheet(title: isNew ? "Add User" : "Edit User", isNew: isNew,
                    canSave: credential.isComplete(password: password, hasSavedPassword: hasSavedPassword),
                    removalTitle: String(localized: "Remove \u{201C}\(credential.user)\u{201D}?"),
                    onSave: {
                        if !store.save(credential, password: password) { KeychainAlert.show(user: credential.user) }
                    },
                    onRemove: { store.remove(credential) }) {
            Section {
                CredentialFields(credential: $credential, password: $password, hasSavedPassword: hasSavedPassword)
            }
        }
        .frame(width: 440)
        .frame(maxHeight: SheetSize.maxHeight)
    }
}

/// The keychain didn't take a password. The old one, if any, is still there.
@MainActor
enum KeychainAlert {
    static func show(user: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "The password for \(user) couldn't be saved.")
        alert.informativeText = String(localized: "Your keychain didn't accept it. Nothing was changed.")
        alert.runModal()
    }
}

/// Sheets grow with their content and only scroll when the screen is too small.
enum SheetSize {
    @MainActor static var maxHeight: CGFloat {
        max(360, (NSScreen.main?.visibleFrame.height ?? 800) - 140)
    }
}
